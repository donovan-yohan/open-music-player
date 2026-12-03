import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:dio/dio.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart' show ProviderScope;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:just_audio/just_audio.dart' show ProcessingState;
import 'package:open_music_player/app/router.dart';
import 'package:open_music_player/core/api/api_client.dart';
import 'package:open_music_player/core/audio/playback_media_item_source.dart';
import 'package:open_music_player/core/audio/playback_session.dart';
import 'package:open_music_player/core/audio/playback_state.dart';
import 'package:open_music_player/core/audio/signed_audio_url_service.dart';
import 'package:open_music_player/core/auth/auth_state.dart';
import 'package:open_music_player/core/commands/command_registry.dart';
import 'package:open_music_player/core/commands/app_command.dart';
import 'package:open_music_player/core/commands/command_widgets.dart';
import 'package:open_music_player/core/download/download_state.dart';
import 'package:open_music_player/core/engine/click_audition_projection.dart';
import 'package:open_music_player/core/engine/playback_engine.dart';
import 'package:open_music_player/core/engine/procedural_click_audio_source.dart';
import 'package:open_music_player/core/engine/timeline_clock.dart';
import 'package:open_music_player/core/engine/voice.dart';
import 'package:open_music_player/core/network/connectivity_service.dart';
import 'package:open_music_player/core/providers/settings_provider.dart';
import 'package:open_music_player/core/services/library_service.dart';
import 'package:open_music_player/core/services/liked_tracks_state.dart';
import 'package:open_music_player/core/storage/offline_database.dart';
import 'package:open_music_player/core/storage/secure_storage.dart';
import 'package:open_music_player/features/desktop/desktop_play_along_panel.dart';
import 'package:open_music_player/features/dj/dj_screen.dart';
import 'package:open_music_player/models/track_analysis.dart';
import 'package:open_music_player/shared/models/models.dart';
import 'package:open_music_player/providers/queue_provider.dart';
import 'package:open_music_player/screens/queue_screen.dart';
import 'package:open_music_player/widgets/stacked_waveform_timeline.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'connect_auth_scope_test.dart' show MemoryTokens, Wire;
import 'support/fake_voice.dart';
import 'flight_shell_capture_test.dart' show loadFlightFonts;

final _revision = List.filled(64, 'a').join();
final _lyricRevision = List.filled(64, 'b').join();
const _tracks = [
  {
    'id': 42,
    'title': 'Northbound Lights',
    'artist': 'The Night Shift',
    'duration_ms': 24000
  },
  {
    'id': 43,
    'title': 'A Different Railway',
    'artist': 'The Night Shift',
    'duration_ms': 24000
  },
  {
    'id': 44,
    'title': 'Apricot Sky',
    'artist': 'Lumen Park',
    'duration_ms': 203000
  },
  {
    'id': 45,
    'title': 'Glass Garden',
    'artist': 'Mara Vale',
    'duration_ms': 192000
  },
  {
    'id': 46,
    'title': 'Night Ferry',
    'artist': 'Satellite Twin',
    'duration_ms': 264000
  },
  {
    'id': 47,
    'title': 'End of the Platform',
    'artist': 'Juniper Vale',
    'duration_ms': 219000
  },
  {
    'id': 48,
    'title': 'Soft Relay',
    'artist': 'June East',
    'duration_ms': 245000
  },
  {
    'id': 49,
    'title': 'Back of the Map',
    'artist': 'Fieldwork',
    'duration_ms': 310000
  },
  {
    'id': 50,
    'title': 'Last Light',
    'artist': 'Dovetail',
    'duration_ms': 184000
  },
  {
    'id': 51,
    'title': 'Halfway Home',
    'artist': 'Lumen Park',
    'duration_ms': 225000
  },
];
const _output = String.fromEnvironment('SOUNDQ_PLAY_ALONG_CAPTURE_DIR');
const _root = ValueKey('routed_play_along_capture');
final _seek = find.byKey(const ValueKey('soundq_desktop_seek'));
final _transport = find.byKey(const ValueKey('soundq_desktop_transport'));
final _lyricsScroll = find.byKey(const ValueKey('play_along_lyrics_scroll'));
const _lines = [
  'The tracks run past the water',
  'Rest easy in the silence',
  'We can take the long way home',
  'I saw the signal changing',
  'All the windows on the hillside',
  'The river held the morning',
  'Keep a light across the water',
  'Let the quiet pull us closer',
  'The long night fell behind us',
  'Beneath the slow returning sky',
  'I’ll wait here at the crossing',
  'There’s nowhere else to go',
  'And when the lights go out',
  'We’ll hear the city breathe',
  'Take the road we always take',
  'The night is almost gone',
  'Meet me where the water turns',
];
final _toggle = find.byTooltip('Play Along');
final _close = find.byTooltip('Close Play Along');
final _panel = find.byKey(const ValueKey('soundq_desktop_play_along'));

void main() {
  testWidgets('routed Library opens Play Along without replacing playback',
      (tester) async {
    final f = await _Fixture.mount(tester);
    await f.start(tester);
    await f.seek(tester, 8800);
    final before = f.playback.snapshot;
    final seeks = f.seeks.length;
    final queue = f.playback.queue.map((e) => e.id).toList();
    final center = tester.getRect(_seek);
    final transport = tester.getRect(_transport);
    final queueButton = tester.getRect(find.byTooltip('Open queue'));
    expect(f.calls, isEmpty);
    await f.capture(tester, '01-library-closed');

    final search = find.byType(TextField);
    final searchState = tester.state(search);
    await tester.enterText(search, 'Northbound');
    await _open(tester);
    expect(_panel, findsOneWidget);
    expect(f.calls.single.queryParameters,
        {'lyrics': 'resolve', 'source_revision': _revision});
    expect(f.calls.single.headers['Authorization'], 'Bearer fixture-access');
    expect(focusIn(_close), isTrue);
    expect(find.text('Northbound'), findsOneWidget);
    expect(tester.state(search), same(searchState));
    expect(tester.getSize(_panel).width, 432);
    expect(tester.getRect(_panel).bottom, transport.top);
    expect(tester.getRect(_transport), transport);
    expect(tester.getRect(_seek), center);
    expect(tester.getRect(find.byTooltip('Open queue')), queueButton);
    expect(tester.getRect(_toggle).right, queueButton.left);
    expect(f.playback.snapshot.currentCueId, before.currentCueId);
    expect(f.playback.snapshot.localPosition, before.localPosition);
    expect(f.playback.queue.map((e) => e.id), queue);
    await f.capture(tester, '02-open-word-timed');

    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await _flush(tester);
    expect(focusIn(_close), isFalse);
    expect(focusIn(_panel), isTrue,
        reason: '${FocusManager.instance.primaryFocus}');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await _flush(tester);
    expect(_panel, findsNothing);
    expect(focusIn(_toggle), isTrue);
    expect(f.playback.snapshot.localPosition, before.localPosition);
    expect(f.playback.queue.map((e) => e.id), queue);
    expect(f.seeks, hasLength(seeks));

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await _flush(tester);
    expect(focusIn(_close), isTrue);
    tester.view.physicalSize = const Size(1024, 650);
    await _flush(tester);
    expect(tester.getSize(_panel).width, 336);
    expect(tester.getSize(_transport).width, 1024);
    expect(tester.state(search), same(searchState));
    await f.capture(tester, '03-compact-word-timed');
    tester.view.physicalSize = const Size(960, 600);
    await _flush(tester);
    expect(_panel, findsNothing);
    expect(_toggle, findsNothing);
    expect(focusIn(_seek), isTrue);
    expect(tester.state(search), same(searchState));
    tester.view.physicalSize = const Size(1440, 900);
    await _flush(tester);
    expect(_panel, findsNothing);
    expect(f.calls, hasLength(2));
    expect(f.playback.snapshot.localPosition, before.localPosition);
    await f.close(tester);
  });

  testWidgets(
      'one source clock drives words, chord gaps, scrub and explicit seek',
      (tester) async {
    final f = await _Fixture.mount(tester);
    await f.start(tester);
    await f.seek(tester, 1700);
    await _open(tester);
    expect(_selectedLine(tester), _lines[1]);
    expect(_underlined(tester), 'Rest ');
    expect(find.bySemanticsLabel('Now: C'), findsOneWidget);
    expect(find.bySemanticsLabel('Next: G'), findsOneWidget);

    // A camera-free, deterministic clock advances the actual PlaybackState.
    await _whilePumping(tester, f.playback.play());
    f.now = f.now.add(const Duration(milliseconds: 2200));
    f.clock.tickForTest();
    await _flush(tester);
    await _whilePumping(tester, f.playback.pause());
    expect(f.playback.snapshot.localPosition.inMilliseconds, 3900);
    expect(find.bySemanticsLabel('No chord'), findsOneWidget);
    expect(find.bySemanticsLabel('Next: G'), findsOneWidget);
    expect(f.calls, hasLength(1));

    final seekCount = f.seeks.length;
    final accepted = f.playback.snapshot.localPosition;
    var frame = 0;
    Future<void> record([int count = 1]) async {
      if (_output.isEmpty) return;
      for (var i = 0; i < count; i++) {
        await tester.pump(const Duration(milliseconds: 83));
        await f.capture(tester,
            'interaction-frames/frame_${(++frame).toString().padLeft(3, '0')}');
      }
    }

    await record(5);
    final size = tester.getSize(_seek);
    final origin = tester.getCenter(_seek);
    var gesture = await tester.startGesture(origin);
    for (var step = 0; step < 6; step++) {
      await gesture.moveBy(Offset(size.width * .015, 0));
      await tester.pump();
      await record();
    }
    final preview = tester.widget<Slider>(_seek).value.round();
    expect(preview, greaterThan(11000));
    expect(_selectedLine(tester), isNot(_lines[2]));
    expect(find.bySemanticsLabel('Now: Am'), findsOneWidget);
    expect(f.playback.snapshot.localPosition, accepted);
    expect(f.seeks, hasLength(seekCount));
    await record(3);
    await gesture.cancel();
    await _flush(tester);
    await record(6);
    expect(_selectedLine(tester), _lines[2]);
    expect(find.bySemanticsLabel('No chord'), findsOneWidget);
    expect(f.seeks, hasLength(seekCount));

    gesture = await tester.startGesture(origin);
    await gesture.moveBy(Offset(size.width * .09, 0));
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await gesture.up();
    await _flush(tester);
    expect(_panel, findsOneWidget);
    expect(f.seeks, hasLength(seekCount));

    gesture = await tester.startGesture(origin);
    for (var step = 0; step < 4; step++) {
      await gesture.moveBy(Offset(size.width * .01, 0));
      await tester.pump();
      await record();
    }
    final committed = tester.widget<Slider>(_seek).value.round();
    await gesture.up();
    await _flush(tester);
    expect(f.playback.snapshot.localPosition.inMilliseconds, committed);
    expect(f.seeks.skip(seekCount), [committed]);

    await record(6);
    final beforeCue = f.seeks.length;
    await tester.tap(find.bySemanticsLabel('Next: F'));
    await _flush(tester);
    expect(f.playback.snapshot.localPosition.inMilliseconds, 17500);
    expect(f.seeks.skip(beforeCue), [17500]);
    await record(8);
    final cue = find.text(_lines[12]);
    expect(cue.hitTestable(), findsOneWidget);
    await tester.tap(cue);
    await _flush(tester);
    expect(f.playback.snapshot.localPosition.inMilliseconds, 16800);
    expect(f.calls, hasLength(1));
    await f.close(tester);
  });

  testWidgets('manual wheel and scroll keys suspend follow without seeking',
      (tester) async {
    final f = await _Fixture.mount(tester);
    await f.start(tester);
    await f.seek(tester, 3100);
    await _open(tester);
    final scroller =
        tester.widget<SingleChildScrollView>(_lyricsScroll).controller!;
    final before = f.seeks.length;
    final cursor = f.playback.snapshot.localPosition;
    final anchor = scroller.offset;
    await tester.sendEventToBinding(PointerScrollEvent(
      kind: PointerDeviceKind.mouse,
      position: tester.getCenter(_lyricsScroll),
      scrollDelta: const Offset(0, 250),
    ));
    await _flush(tester);
    expect(find.text('Follow playback'), findsOneWidget);
    expect(scroller.offset, greaterThan(anchor));
    expect(f.playback.snapshot.localPosition, cursor);
    expect(f.seeks, hasLength(before));
    await f.capture(tester, '04-scrolled-follow-paused');

    await tester.tap(find.text('Follow playback'));
    await _flush(tester);
    expect(scroller.offset, closeTo(anchor, 1));
    expect(focusIn(find.bySemanticsLabel(RegExp('^${_lines[2]},'))), isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await _until(tester, () => f.playback.snapshot.playing);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await _until(tester, () => !f.playback.snapshot.playing);
    expect(f.seeks.skip(before), everyElement(cursor.inMilliseconds));
    final afterTransport = f.seeks.length;
    await tester.sendKeyEvent(LogicalKeyboardKey.pageDown);
    await _flush(tester);
    expect(scroller.offset, greaterThan(anchor));
    expect(find.text('Follow playback'), findsOneWidget);
    expect(f.playback.snapshot.localPosition, cursor);
    expect(f.seeks, hasLength(afterTransport));

    await tester.tap(find.text('Follow playback'));
    await _flush(tester);
    final viewport = tester.getRect(_lyricsScroll);
    final thumb = await tester.startGesture(
      Offset(viewport.right - 2, viewport.top + 40),
      kind: PointerDeviceKind.mouse,
    );
    await thumb.moveBy(const Offset(0, 25));
    await tester.pump();
    await thumb.moveBy(const Offset(0, 105));
    await thumb.up();
    await _flush(tester);
    expect(find.text('Follow playback'), findsOneWidget);
    expect(scroller.offset, greaterThan(anchor));
    expect(f.playback.snapshot.localPosition, cursor);
    expect(f.seeks, hasLength(afterTransport));
    expect(f.calls, hasLength(1));
    await f.close(tester);
  });

  testWidgets('Follow playback anchors lyric gaps without selecting a cue',
      (tester) async {
    final f = await _Fixture.mount(tester);
    try {
      await f.start(tester);
      f.respond = (r) => _json(_document(r, lyricStartMs: 100));
      await f.seek(tester, 10000); // Line 7: 9900..11200.
      await _open(tester);
      final scroll =
          tester.widget<SingleChildScrollView>(_lyricsScroll).controller!;
      final anchor = scroll.offset;
      expect(anchor, greaterThan(0));

      for (final (position, offset) in [(11200, anchor), (50, 0.0)]) {
        await tester.sendEventToBinding(PointerScrollEvent(
          kind: PointerDeviceKind.mouse,
          position: tester.getCenter(_lyricsScroll),
          scrollDelta: const Offset(0, 480),
        ));
        await tester.pump();
        final follow = find.text('Follow playback');
        expect(follow, findsOneWidget);
        await f.seek(tester, position);
        expect(_selectedLine(tester), isNull);
        expect(_underlined(tester), isNull);
        expect(scroll.offset, greaterThan(offset + 1));
        final before = f.seeks.length;
        await tester.tap(follow);
        await tester.pump();
        expect(scroll.offset, closeTo(offset, 1));
        await tester.pump();
        expect(FocusManager.instance.primaryFocus?.debugLabel,
            'Play Along lyrics');
        expect(_selectedLine(tester), isNull);
        expect(_underlined(tester), isNull);
        expect(f.playback.snapshot.localPosition.inMilliseconds, position);
        expect(f.seeks, hasLength(before));
      }
      // An automatic jump from one gap to another also moves the anchor.
      await f.seek(tester, 11200);
      expect(scroll.offset, closeTo(anchor, 1));
      expect(_selectedLine(tester), isNull);
      expect(f.calls, hasLength(1));
    } finally {
      await f.close(tester);
    }
  });

  testWidgets('Follow focus does not survive removal of the lyric viewport',
      (tester) async {
    final f = await _Fixture.mount(tester);
    final held = Completer<ResponseBody>();
    try {
      await f.start(tester);
      await f.seek(tester, 3100);
      f.respond = (r) async {
        if (f.calls.length == 2) return held.future;
        return _json(_document(r,
            chordStatus: f.calls.length == 1 ? 'pending' : 'ready'));
      };
      await _open(tester);
      final panelType = find.byType(DesktopPlayAlongPanel);
      final panel = tester.widget<DesktopPlayAlongPanel>(panelType);
      final visit = panel.visit!;
      final outside = panel.closeFocus;
      await tester.sendEventToBinding(PointerScrollEvent(
        kind: PointerDeviceKind.mouse,
        position: tester.getCenter(_lyricsScroll),
        scrollDelta: const Offset(0, 250),
      ));
      await tester.pump(const Duration(seconds: 2)); // Enter the held poll.
      await _until(tester, () => f.calls.length == 2);
      final follow = find.text('Follow playback');
      expect(follow, findsOneWidget);
      await tester.tap(follow); // Queue focus, but do not paint yet.
      held.complete(_json(_document(f.calls.last, lyricRevision: '')));
      for (var turn = 0;
          turn < 60 && visit.lyricRead?.document.lyrics.cues != null;
          turn++) {
        await tester.idle();
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)));
      }
      expect(visit.lyricRead?.document.lyrics.cues, isNull);
      expect(_lyricsScroll, findsOneWidget,
          reason:
              'The request must be retired in the very frame that unmounts');
      await tester.pump();
      expect(_lyricsScroll, findsNothing);
      expect(
          tester.widget<DesktopPlayAlongPanel>(panelType).visit, same(visit));

      await tester.tap(find.text('Find timed lyrics'));
      outside.requestFocus();
      await _until(tester, () => _lyricsScroll.evaluate().isNotEmpty);
      expect(
          tester.widget<DesktopPlayAlongPanel>(panelType).visit, same(visit));
      expect(FocusManager.instance.primaryFocus, same(outside),
          reason: 'Remount must not consume the old Follow activation');

      // Whole panel unmount after a genuine activation is safe as well.
      await tester.sendEventToBinding(PointerScrollEvent(
        kind: PointerDeviceKind.mouse,
        position: tester.getCenter(_lyricsScroll),
        scrollDelta: const Offset(0, 250),
      ));
      await tester.pump();
      expect(follow, findsOneWidget);
      await tester.tap(follow);
      await tester.tap(_close);
      await tester.pump();
      expect(_panel, findsNothing);
      await tester.pump();
      expect(focusIn(_toggle), isTrue);
      expect(tester.takeException(), isNull);
    } finally {
      if (!held.isCompleted) held.complete(_json({}, 500));
      await f.close(tester);
    }
  });

  testWidgets(
      'analysis is explicit, respects busy, polls, and retains registered lyrics',
      (tester) async {
    final f = await _Fixture.mount(tester);
    await f.start(tester);
    var status = 'not_requested';
    var busy = true;
    var revokeLyric = false;
    f.respond = (request) {
      if (request.method == 'POST') {
        if (busy) return _json({'code': 'CHORD_WORKER_BUSY'}, 503, '3');
        status = 'pending';
        return _json({'status': 'pending'}, 202);
      }
      return _json(_document(request,
          chordStatus: status, lyricRevision: revokeLyric ? '' : null));
    };
    await _open(tester);
    expect(f.calls.map((c) => c.method), ['GET']);
    expect(find.text('Generate chords'), findsOneWidget);
    expect(find.text(_lines[0]), findsOneWidget);
    await tester.tap(find.text('Generate chords'));
    await _until(
        tester, () => find.text('Chord worker is busy').evaluate().isNotEmpty);
    expect(f.calls.map((c) => c.method), ['GET', 'POST']);
    expect(f.calls.last.path, '/tracks/42/play-along/chords');
    expect(f.calls.last.data, {'source_revision': _revision});
    expect(_button(tester, 'Retry chord analysis').onPressed, isNull);
    busy = false;
    await tester.pump(const Duration(seconds: 2));
    expect(_button(tester, 'Retry chord analysis').onPressed, isNull);
    await tester.pump(const Duration(seconds: 1));
    expect(f.calls, hasLength(2));
    await tester.tap(find.text('Generate chords'));
    await _until(tester, () => f.calls.length == 3);
    expect(find.text('Preparing chords…'), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    await _until(tester, () => f.calls.length == 4);
    expect(f.calls.map((c) => c.method), ['GET', 'POST', 'POST', 'GET']);
    expect(f.calls.last.queryParameters, isEmpty);
    expect(find.text(_lines[0]), findsOneWidget);
    revokeLyric = true;
    status = 'ready';
    await tester.pump(const Duration(seconds: 2));
    await _until(tester, () => find.text('Estimated').evaluate().isNotEmpty);
    expect(find.text(_lines[0]), findsNothing);
    expect(find.text('Find timed lyrics'), findsOneWidget);
    expect(find.bySemanticsLabel('Now: C'), findsOneWidget);
    expect(find.text('Estimated'), findsOneWidget);
    expect(f.calls, hasLength(5));
    await f.close(tester);
  });

  for (final lateBusy in [false, true]) {
    testWidgets(
        lateBusy
            ? 'retired chord POST cannot install Retry-After after EOF rewind'
            : 'chord Retry-After survives EOF rewind and dock reopen',
        (tester) async {
      final f = await _Fixture.mount(tester);
      final lateReply = Completer<ResponseBody>();
      _SeekHold? seek;
      final posts = <RequestOptions>[];
      var afterEof = false;
      ResponseBody busy() => _json({'code': 'CHORD_WORKER_BUSY'}, 503, '3');
      f.respond = (request) {
        if (request.method == 'POST') {
          posts.add(request);
          if (posts.length == 1) {
            if (lateBusy) return lateReply.future;
            return busy();
          }
          return _json({'status': 'pending'}, 202);
        }
        return _json(_document(request,
            chordStatus: 'not_requested',
            lyricTag: afterEof ? 'Rewound ' : 'Before EOF '));
      };
      try {
        await f.start(tester);
        await f.seek(tester, 3000);
        await _open(tester);
        final outgoing = tester
            .widget<DesktopPlayAlongPanel>(find.byType(DesktopPlayAlongPanel))
            .visit!;
        final cue = f.playback.snapshot.currentCueId;
        final voice = f.activeVoice;
        final beforePost = tester.binding.clock.now();
        Future<void>? oldPost;
        if (lateBusy) {
          // Await the retired visit's actual response continuation below.
          oldPost = outgoing.requestChords();
          await _until(tester, () => posts.length == 1);
        } else {
          await tester.tap(find.text('Generate chords'));
          await _until(tester, () => outgoing.chordBusy);
          expect(_button(tester, 'Retry chord analysis').onPressed, isNull);
          expect(
              await f.storage.refreshSession(
                  outgoing.source.authScope,
                  (_) async => (
                        accessToken: 'rotated-access',
                        refreshToken: 'rotated-refresh',
                      )),
              isTrue);
        }
        expect(posts.single.path, '/tracks/42/play-along/chords');
        expect(posts.single.data, {'source_revision': _revision});
        expect(posts.single.headers['Authorization'], 'Bearer fixture-access');

        final hold = seek = voice.holdNextSeek();
        final slider = tester.getRect(_seek);
        await tester.tapAt(Offset(slider.left + 1, slider.center.dy));
        await tester.idle();
        expect(hold.entered.isCompleted, isTrue);
        expect(await hold.entered.future, 0);
        afterEof = true;
        await _publishVoice(tester, f, VoiceEventKind.completed);
        expect(outgoing.isCurrent, isFalse);
        expect(f.playback.capturePlayAlongSource(), isNull);
        expect(find.text('Before EOF ${_lines[0]}'), findsNothing);
        expect(f.calls.map((r) => r.method), ['GET', 'POST']);

        hold.release.complete();
        await _until(tester,
            () => find.text('Rewound ${_lines[0]}').evaluate().isNotEmpty);
        final renewed = tester
            .widget<DesktopPlayAlongPanel>(find.byType(DesktopPlayAlongPanel))
            .visit!;
        expect(renewed.isCurrent, isTrue);
        expect(renewed.source.sameLifetime(outgoing.source), isFalse);
        expect(f.playback.snapshot.currentCueId, cue);
        expect(f.playback.snapshot.localPosition, Duration.zero);
        expect(f.playback.snapshot.playing, isFalse);
        expect(f.activeVoice, same(voice));
        expect(f.calls.map((r) => r.method), ['GET', 'POST', 'GET']);
        final read = f.calls.last;
        expect(read.path, '/tracks/42/play-along');
        expect(read.queryParameters,
            {'lyrics': 'resolve', 'source_revision': _revision});
        final token = lateBusy ? 'fixture-access' : 'rotated-access';
        expect(read.headers['Authorization'], 'Bearer $token');
        expect(renewed.chords?.name, 'notRequested');
        expect(find.text('Before EOF ${_lines[0]}'), findsNothing);

        if (oldPost != null) {
          lateReply.complete(busy());
          await _whilePumping(tester, oldPost);
          await _paintAdmission(tester);
          expect(find.text('Chord worker is busy'), findsNothing);
          expect(posts, hasLength(1));
        } else {
          await tester.pump(const Duration(milliseconds: 500));
          expect(tester.binding.clock.now().difference(beforePost),
              lessThan(const Duration(seconds: 3)));
          final earlyAction = find.text('Generate chords').evaluate().isNotEmpty
              ? 'Generate chords'
              : 'Retry chord analysis';
          await tester.tap(find.text(earlyAction));
          await _flush(tester);
          expect(posts, hasLength(1),
              reason: 'The renewed capture must not send an early second POST');
          expect(find.text('Chord worker is busy'), findsOneWidget);
          expect(_button(tester, 'Retry chord analysis').onPressed, isNull);
          // Also exercise the write guard separately from the disabled button.
          await _whilePumping(tester, renewed.requestChords());
          expect(posts, hasLength(1));

          await tester.tap(_close);
          await _flush(tester);
          await _open(tester);
          expect(tester.binding.clock.now().difference(beforePost),
              lessThan(const Duration(seconds: 3)));
          expect(_button(tester, 'Retry chord analysis').onPressed, isNull);
          expect(f.calls.map((r) => r.method), ['GET', 'POST', 'GET', 'GET']);
          await tester.pump(const Duration(seconds: 3));
          expect(find.text('Chord worker is busy'), findsNothing);
          expect(posts, hasLength(1), reason: 'Expiry must not auto-submit');
        }
        expect(_button(tester, 'Generate chords').onPressed, isNotNull);
        await tester.tap(find.text('Generate chords'));
        await _until(
            tester, () => find.text('Preparing chords…').evaluate().isNotEmpty);
        expect(posts, hasLength(2));
        expect(posts.last.path, '/tracks/42/play-along/chords');
        expect(posts.last.data, {'source_revision': _revision});
        expect(posts.last.headers['Authorization'], 'Bearer $token');
      } finally {
        if (seek != null && !seek.release.isCompleted) {
          seek.release.complete();
        }
        if (!lateReply.isCompleted) lateReply.complete(busy());
        await f.close(tester);
      }
    });
  }

  for (final change in ['track', 'revision', 'account']) {
    testWidgets('chord Retry-After is isolated from a different $change',
        (tester) async {
      final f = await _Fixture.mount(tester);
      var posts = 0;
      f.respond = (request) {
        if (request.method == 'POST') {
          posts++;
          return _json({'code': 'CHORD_WORKER_BUSY'}, 503, '10');
        }
        return _json(_document(request, chordStatus: 'not_requested')
          ..['source_revision'] = f.revision);
      };
      try {
        await f.start(tester);
        await _open(tester);
        final original = tester
            .widget<DesktopPlayAlongPanel>(find.byType(DesktopPlayAlongPanel))
            .visit!;
        final beforePost = tester.binding.clock.now();
        await tester.tap(find.text('Generate chords'));
        await _until(tester, () => original.chordBusy);
        expect(posts, 1);

        if (change == 'track') {
          await _whilePumping(tester, f.playback.skipToNext());
        } else {
          if (change == 'revision') {
            f.revision = List.filled(64, 'c').join();
          } else {
            await _whilePumping(tester, f.playback.retireAccount());
            await f.storage.saveTokens(
                accessToken: 'replacement-access',
                refreshToken: 'replacement-refresh');
          }
          await tester
              .tap(find.byKey(const ValueKey('library_track_title_42')));
        }
        await _until(tester, () => f.calls.length == 3);
        final different = tester
            .widget<DesktopPlayAlongPanel>(find.byType(DesktopPlayAlongPanel))
            .visit!;
        expect(original.isCurrent, isFalse);
        expect(different.source.trackId, change == 'track' ? 43 : 42);
        expect(different.source.sourceRevision, f.revision);
        expect(original.source.authScope.isCurrent, change != 'account');
        expect(_button(tester, 'Generate chords').onPressed, isNotNull);
        await tester.tap(find.text('Generate chords'));
        await _until(tester, () => different.chordBusy);
        expect(posts, 2);
        expect(f.calls.last.path,
            '/tracks/${change == 'track' ? 43 : 42}/play-along/chords');
        expect(f.calls.last.data, {'source_revision': f.revision});
        expect(f.calls.last.headers['Authorization'],
            'Bearer ${change == 'account' ? 'replacement-access' : 'fixture-access'}');

        if (change != 'account') {
          // Both wire targets got a busy reply; traversing back must retain A's
          // independent deadline even with newly issued signed credentials.
          f.revision = _revision;
          await tester
              .tap(find.byKey(const ValueKey('library_track_title_42')));
          await _until(tester, () => f.calls.length == 5);
          final returned = tester
              .widget<DesktopPlayAlongPanel>(find.byType(DesktopPlayAlongPanel))
              .visit!;
          expect(returned.source.sameLifetime(original.source), isFalse);
          expect(
              identical(returned.source.authScope, original.source.authScope),
              isFalse);
          expect(returned.source.trackId, 42);
          expect(returned.source.sourceRevision, _revision);
          expect(tester.binding.clock.now().difference(beforePost),
              lessThan(const Duration(seconds: 10)));
          expect(find.text('Chord worker is busy'), findsOneWidget,
              reason: 'Busy on another target must not overwrite A’s deadline');
          expect(_button(tester, 'Retry chord analysis').onPressed, isNull);
          expect(posts, 2);
        }
      } finally {
        await f.close(tester);
      }
    });
  }

  testWidgets('lane retries do not regenerate chords or re-resolve lyrics',
      (tester) async {
    final f = await _Fixture.mount(tester);
    await f.start(tester);
    var lyrics = 'retryable';
    var readFail = false;
    f.respond = (request) => readFail && request.queryParameters.isEmpty
        ? _json({'code': 'SERVER_ERROR'}, 500)
        : _json(
            _document(request, lyricStatus: lyrics, chordStatus: 'invalid'));
    await _open(tester);
    expect(find.text('Retry lyrics'), findsOneWidget);
    expect(find.text('Check chords'), findsOneWidget);
    readFail = true;
    await tester.tap(find.text('Check chords'));
    await _until(
        tester,
        () =>
            f.calls.length == 2 &&
            _button(tester, 'Retry lyrics').onPressed != null);
    expect(f.calls.last.queryParameters, isEmpty);
    expect(find.text('Retry lyrics'), findsOneWidget);
    lyrics = 'ready';
    await tester.tap(find.text('Retry lyrics'));
    await _until(tester, () => find.text(_lines[0]).evaluate().isNotEmpty);
    expect(f.calls.map((c) => c.method), ['GET', 'GET', 'GET']);
    expect(f.calls.last.queryParameters['lyrics'], 'resolve');
    expect(find.text(_lines[0]), findsOneWidget);
    expect(find.text('Check chords'), findsOneWidget);
    await f.close(tester);
  });

  testWidgets(
      'uncertain chord submission stays GET-only after a held check is retired',
      (tester) async {
    final f = await _Fixture.mount(tester);
    final held = Completer<ResponseBody>();
    RequestOptions? oldCheck;
    var status = 'not_requested';
    var loseReply = true;
    f.respond = (request) {
      if (request.method == 'POST') {
        final receipt = _json({'status': 'pending'}, 202);
        if (loseReply) {
          receipt.stream = receipt.stream.asyncExpand((chunk) async* {
            yield chunk.sublist(0, 4);
            throw const HttpException('Connection closed while receiving data');
          });
        }
        return receipt;
      }
      if (request.queryParameters.isEmpty && oldCheck == null) {
        oldCheck = request;
        return held.future;
      }
      return _json(_document(request, chordStatus: status));
    };
    try {
      await f.start(tester);
      final voice = f.activeVoice;
      final source = f.playback.capturePlayAlongSource()!;
      final selection = f.playback.snapshot.currentCueId!;
      await _open(tester);
      await tester.tap(find.text('Generate chords'));
      await _until(
          tester, () => find.text('Check chords').evaluate().isNotEmpty);
      expect(f.calls.map((r) => (r.method, r.path)), [
        ('GET', '/tracks/42/play-along'),
        ('POST', '/tracks/42/play-along/chords'),
      ]);
      expect(f.calls.last.data, {'source_revision': _revision});

      final outgoing = tester
          .widget<DesktopPlayAlongPanel>(find.byType(DesktopPlayAlongPanel))
          .visit!;
      // Await the actual mounted visit's continuation, not just adapter exit.
      final checking = outgoing.checkChords();
      await _until(tester, () => oldCheck != null);
      expect(f.calls.last, same(oldCheck));
      expect(oldCheck!.method, 'GET');
      expect(oldCheck!.path, '/tracks/42/play-along');
      expect(oldCheck!.queryParameters, isEmpty);
      expect(oldCheck!.headers['Authorization'], 'Bearer fixture-access');
      expect(outgoing.chordChecking, isTrue);
      await _emitReadiness(
          tester, f, voice, selection, VoiceEventKind.buffering);
      expect(outgoing.isCurrent, isFalse);
      expect(f.playback.capturePlayAlongSource(), isNull);
      await _emitReadiness(tester, f, voice, selection, VoiceEventKind.ready);
      final renewed = tester
          .widget<DesktopPlayAlongPanel>(find.byType(DesktopPlayAlongPanel))
          .visit!;
      expect(renewed, isNot(same(outgoing)));
      expect(renewed.source.sameLifetime(source), isTrue);
      expect(f.calls, hasLength(3));
      held.complete(_json(_document(oldCheck!, chordStatus: 'ready')));
      await _whilePumping(tester, checking);
      await _flush(tester);
      expect(find.text('Estimated'), findsNothing);
      expect(find.text('Generate chords'), findsNothing,
          reason: 'A retired GET cannot settle the uncertain POST.');
      expect(_button(tester, 'Check chords').onPressed, isNotNull);
      await _whilePumping(tester, renewed.requestChords());
      expect(f.calls, hasLength(3));

      status = 'invalid';
      await tester.tap(find.text('Check chords'));
      await _until(tester, () => f.calls.length == 4 && !renewed.inFlight);
      expect(find.text('Check chords'), findsOneWidget);
      expect(find.text('Generate chords'), findsNothing);
      status = 'pending';
      await tester.tap(find.text('Check chords'));
      await _until(
          tester, () => find.text('Preparing chords…').evaluate().isNotEmpty);
      expect(f.calls, hasLength(5));
      status = 'failed';
      await tester.pump(const Duration(seconds: 2));
      await _until(tester,
          () => find.text('Retry chord analysis').evaluate().isNotEmpty);
      expect(f.calls.skip(2).map((r) => (r.method, r.path, r.uri.query)),
          List.filled(4, ('GET', '/tracks/42/play-along', '')));

      loseReply = false;
      await tester.tap(find.text('Retry chord analysis'));
      await _until(tester, () => renewed.chordPending);
      expect(f.calls, hasLength(7));
      expect((f.calls.last.method, f.calls.last.path),
          ('POST', '/tracks/42/play-along/chords'));
      expect(f.calls.last.data, {'source_revision': _revision});
    } finally {
      if (!held.isCompleted) held.complete(_json({}, 500));
      await f.close(tester);
    }
  });

  for (final retire in [true, false]) {
    testWidgets(
        retire
            ? 'successful chord POST stays GET-only through same-source retirement'
            : 'successful chord POST installs a chart only after its current GET',
        (tester) async {
      final f = await _Fixture.mount(tester);
      final receipt = Completer<ResponseBody>();
      final confirmation = Completer<ResponseBody>();
      RequestOptions? confirming;
      var status = 'not_requested';
      var failCheck = false;
      f.respond = (request) {
        if (request.method == 'POST') return receipt.future;
        if (request.queryParameters.isEmpty && confirming == null) {
          confirming = request;
          return confirmation.future;
        }
        if (failCheck && request.queryParameters.isEmpty) {
          return _json({'code': 'SERVER_ERROR'}, 500);
        }
        return _json(_document(request, chordStatus: status));
      };
      try {
        await f.start(tester);
        final source = f.playback.capturePlayAlongSource()!;
        await _open(tester);
        final outgoing = tester
            .widget<DesktopPlayAlongPanel>(find.byType(DesktopPlayAlongPanel))
            .visit!;
        final initialRead = outgoing.chordRead!;
        expect(initialRead.document.chords.chart, isNull);
        await tester.tap(find.text('Generate chords'));
        await _until(
            tester, () => outgoing.chordSubmitting && f.calls.length == 2);
        expect(f.calls.last.data, {'source_revision': _revision});
        // A ready POST is only a receipt. Its valid chart deliberately
        // disagrees with the confirming GET (Now: C).
        receipt.complete(_json({
          'status': 'ready',
          'chart': {
            'analyzer': 'chordino',
            'analyzer_version': '1.0',
            'duration_ms': 24000,
            'segments': [
              {'start_ms': 0, 'end_ms': 24000, 'symbol': 'Dm'},
            ],
          },
        }));
        await _until(tester, () => confirming != null);
        expect(outgoing.chordChecking, isTrue);
        expect(outgoing.chordSubmitting, isFalse);
        expect(outgoing.confirmingChordReceipt, isTrue);
        expect(f.calls.last, same(confirming));
        expect((confirming!.method, confirming!.path),
            ('GET', '/tracks/42/play-along'));
        expect(confirming!.queryParameters, isEmpty);
        expect(confirming!.headers['Authorization'], 'Bearer fixture-access');
        expect(outgoing.source.sameLifetime(source), isTrue);
        expect(outgoing.source.authScope, same(source.authScope));
        expect(outgoing.chordRead, same(initialRead));
        expect(find.text('Checking chords…'), findsOneWidget);
        expect(find.text('Estimated'), findsNothing);
        expect(find.bySemanticsLabel('Now: Dm'), findsNothing);
        if (!retire) {
          confirmation
              .complete(_json(_document(confirming!, chordStatus: 'ready')));
          await _until(
              tester, () => find.text('Estimated').evaluate().isNotEmpty);
          expect(outgoing.confirmingChordReceipt, isFalse);
          expect(outgoing.chordRead!.source, same(outgoing.source));
          expect(find.bySemanticsLabel('Now: Dm'), findsNothing);
          expect(find.bySemanticsLabel('Now: C'), findsOneWidget);
          expect(f.calls.map((r) => (r.method, r.path)), [
            ('GET', '/tracks/42/play-along'),
            ('POST', '/tracks/42/play-along/chords'),
            ('GET', '/tracks/42/play-along'),
          ]);
          return;
        }

        await _publishVoice(tester, f, VoiceEventKind.buffering);
        expect(outgoing.isCurrent, isFalse);
        expect(f.playback.capturePlayAlongSource(), isNull);
        await _publishVoice(tester, f, VoiceEventKind.ready);
        final renewed = tester
            .widget<DesktopPlayAlongPanel>(find.byType(DesktopPlayAlongPanel))
            .visit!;
        expect(renewed, isNot(same(outgoing)));
        expect(renewed.source.sameLifetime(source), isTrue);
        expect(renewed.isCurrent, isTrue);
        expect(f.calls, hasLength(3));
        expect(find.text('Generate chords'), findsNothing,
            reason: 'An accepted POST still needs a current confirming GET.');
        expect(_button(tester, 'Check chords').onPressed, isNotNull);
        await _whilePumping(tester, renewed.requestChords());
        expect(f.calls, hasLength(3));

        confirmation
            .complete(_json(_document(confirming!, chordStatus: 'ready')));
        await _whilePumping(
            tester, confirming!.cancelToken!.whenCancel.then<void>((_) {}));
        await _flush(tester);
        expect(outgoing.chordRead?.document.chords.chart, isNull);
        expect(find.text('Estimated'), findsNothing);
        expect(_button(tester, 'Check chords').onPressed, isNotNull);
        failCheck = true;
        await tester.tap(find.text('Check chords'));
        await _until(tester, () => f.calls.length == 4 && !renewed.inFlight);
        expect(find.text('Generate chords'), findsNothing);
        expect(_button(tester, 'Check chords').onPressed, isNotNull);
        failCheck = false;
        status = 'invalid';
        await tester.tap(find.text('Check chords'));
        await _until(tester, () => f.calls.length == 5 && !renewed.inFlight);
        expect(_button(tester, 'Check chords').onPressed, isNotNull);
        status = 'ready';
        await tester.tap(find.text('Check chords'));
        await _until(
            tester, () => find.text('Estimated').evaluate().isNotEmpty);
        expect(find.bySemanticsLabel('Now: C'), findsOneWidget);
        expect(find.text('Check chords'), findsNothing);
        expect(f.calls.map((r) => (r.method, r.path, r.uri.query)), [
          (
            'GET',
            '/tracks/42/play-along',
            'lyrics=resolve&source_revision=$_revision'
          ),
          ('POST', '/tracks/42/play-along/chords', ''),
          ...List.filled(4, ('GET', '/tracks/42/play-along', '')),
        ]);
      } finally {
        if (!receipt.isCompleted) receipt.complete(_json({}, 500));
        if (!confirmation.isCompleted) confirmation.complete(_json({}, 500));
        await f.close(tester);
      }
    });
  }

  for (final replaceAccount in [false, true]) {
    testWidgets(
        'uncertain chord submission does not bind to a replacement '
        '${replaceAccount ? 'account on the same track' : 'source'}',
        (tester) async {
      final f = await _Fixture.mount(tester);
      final held = Completer<ResponseBody>();
      RequestOptions? oldCheck;
      final newTrack = replaceAccount ? 42 : 43;
      final newToken = replaceAccount ? 'replacement-access' : 'fixture-access';
      f.respond = (request) {
        if (request.method == 'POST') throw _lostChordReply(request);
        if (request.queryParameters.isEmpty) {
          if (oldCheck != null) throw StateError('Unexpected second check');
          oldCheck = request;
          return held.future;
        }
        return _json(_document(request, chordStatus: 'not_requested'));
      };
      try {
        await f.start(tester);
        await _open(tester);
        await tester.tap(find.text('Generate chords'));
        await _until(
            tester, () => find.text('Check chords').evaluate().isNotEmpty);
        final outgoing = tester
            .widget<DesktopPlayAlongPanel>(find.byType(DesktopPlayAlongPanel))
            .visit!;
        expect(outgoing.inFlight, isFalse);
        expect(f.calls.map((r) => r.method), ['GET', 'POST']);
        final checking = outgoing.checkChords();
        await _until(tester, () => oldCheck != null);
        expect(oldCheck!.method, 'GET');
        expect(oldCheck!.path, '/tracks/42/play-along');
        expect(oldCheck!.headers['Authorization'], 'Bearer fixture-access');
        if (replaceAccount) {
          await _whilePumping(tester, f.playback.retireAccount());
          await f.storage.saveTokens(
              accessToken: newToken, refreshToken: 'replacement-refresh');
          expect(f.playback.capturePlayAlongSource(), isNull);
          await tester
              .tap(find.byKey(const ValueKey('library_track_title_42')));
          await _until(
              tester, () => f.playback.capturePlayAlongSource()?.trackId == 42);
        } else {
          await _whilePumping(tester, f.playback.skipToNext());
        }
        await _until(tester, () => f.calls.length == 4);
        final fresh = tester
            .widget<DesktopPlayAlongPanel>(find.byType(DesktopPlayAlongPanel))
            .visit!;
        expect(outgoing.isCurrent, isFalse);
        expect(fresh.source.sameLifetime(outgoing.source), isFalse);
        expect(fresh.source.trackId, newTrack);
        expect(fresh.source.sourceRevision, outgoing.source.sourceRevision);
        expect(f.calls.last.path, '/tracks/$newTrack/play-along');
        expect(f.calls.last.headers['Authorization'], 'Bearer $newToken');
        expect(f.calls.last.queryParameters,
            {'lyrics': 'resolve', 'source_revision': _revision});
        held.complete(_json(_document(oldCheck!, chordStatus: 'ready')));
        await _whilePumping(tester, checking);
        await _until(tester, () => !fresh.inFlight);
        expect(find.text('Estimated'), findsNothing);
        expect(find.text('Check chords'), findsNothing);
        expect(_button(tester, 'Generate chords').onPressed, isNotNull);
        expect(f.calls.map((r) => r.method), ['GET', 'POST', 'GET', 'GET']);
      } finally {
        if (!held.isCompleted) held.complete(_json({}, 500));
        await f.close(tester);
      }
    });
  }

  testWidgets(
      'late old occurrence, closed visit, and pushed route cannot publish',
      (tester) async {
    final f = await _Fixture.mount(tester);
    await f.start(tester);
    final retired = Completer<ResponseBody>();
    f.respond = (request) {
      if (request.path.contains('/42/')) return retired.future;
      return _json(_document(request, lyricTag: 'Different '));
    };
    await _open(tester, held: true);
    expect(f.calls, hasLength(1));
    expect(find.text('Finding timed lyrics…'), findsOneWidget);
    await _whilePumping(tester, f.playback.skipToNext());
    await _flush(tester);
    expect(f.playback.capturePlayAlongSource()?.trackId, 43);
    expect(f.calls.last.path, '/tracks/43/play-along');
    expect(find.text('Different ${_lines[0]}'), findsOneWidget);
    retired.complete(_json(_document(f.calls.first, lyricTag: 'Retired ')));
    await _flush(tester);
    expect(find.text('Retired ${_lines[0]}'), findsNothing);
    expect(find.text('Different ${_lines[0]}'), findsOneWidget);
    await tester.tap(_close);
    await _flush(tester);

    final closed = Completer<ResponseBody>();
    f.respond = (_) => closed.future;
    await _open(tester, held: true);
    final closedCall = f.calls.last;
    await tester.tap(_close);
    await _flush(tester);
    expect(_panel, findsNothing);
    closed.complete(_json(_document(closedCall, lyricTag: 'Closed ')));
    await _flush(tester);
    expect(_panel, findsNothing);

    final navigated = Completer<ResponseBody>();
    f.respond = (_) => navigated.future;
    await _open(tester, held: true);
    final routeCall = f.calls.last;
    final position = f.playback.snapshot.localPosition;
    final queue = f.playback.queue.map((e) => e.id).toList();
    unawaited(f.router.push('/mixes'));
    await _flush(tester);
    expect(find.text('Saved mixes'), findsWidgets);
    navigated.complete(_json(_document(routeCall, lyricTag: 'Covered ')));
    await _flush(tester);
    f.router.pop();
    await _flush(tester);
    expect(_panel, findsNothing);
    expect(f.playback.snapshot.localPosition, position);
    expect(f.playback.queue.map((e) => e.id), queue);
    f.respond = (request) => _json(_document(request, lyricTag: 'Fresh '));
    await _open(tester);
    expect(find.text('Fresh ${_lines[0]}'), findsOneWidget);
    expect(find.text('Covered ${_lines[0]}'), findsNothing);
    expect(f.calls, hasLength(5));
    await f.close(tester);
  });

  testWidgets(
      'buffering blocks authenticated chord dispatch and retains accepted lyrics',
      (tester) async {
    final f = await _Fixture.mount(tester);
    await f.start(tester);
    final voice = f.activeVoice;
    final selection = f.playback.snapshot.currentCueId!;
    final gate = Completer<void>();
    final entered = Completer<RequestOptions>();
    final settled = Completer<void>();
    f.respond = (request) => request.method == 'POST'
        ? _json({'status': 'pending'}, 202)
        : _json(_document(request, chordStatus: 'not_requested'));
    await _open(tester);
    f.dio.interceptors
        .add(InterceptorsWrapper(onRequest: (options, handler) async {
      if (options.method == 'POST' && !entered.isCompleted) {
        entered.complete(options);
        await gate.future;
      }
      handler.next(options);
    }, onError: (error, handler) {
      if (error.requestOptions.method == 'POST' && !settled.isCompleted) {
        settled.complete();
      }
      handler.next(error);
    }));
    try {
      await tester.tap(find.text('Generate chords'));
      await _until(tester, () => entered.isCompleted);
      expect((await entered.future).headers['Authorization'],
          'Bearer fixture-access');
      expect(f.calls.map((c) => c.method), ['GET']);
      await _emitReadiness(
          tester, f, voice, selection, VoiceEventKind.buffering);
      expect(f.playback.snapshot.processingState, ProcessingState.ready);
      expect(f.playback.snapshot.currentCueId, selection);
      gate.complete();
      await _until(tester,
          () => settled.isCompleted || f.calls.any((c) => c.method == 'POST'));
      expect(f.calls.any((c) => c.method == 'POST'), isFalse,
          reason: 'Buffered voice must not send the held authenticated POST');
      expect(find.text(_lines[0]), findsNothing);
      await f.capture(tester, 'readiness-01-buffering');
      await _emitReadiness(tester, f, voice, selection, VoiceEventKind.ready);
      await _until(tester, () => find.text(_lines[0]).evaluate().isNotEmpty);
      expect(f.calls.map((c) => c.method), ['GET']);
      await f.capture(tester, 'readiness-02-same-source-ready');
      await tester.tap(find.text('Check chords'));
      await _until(
          tester, () => find.text('Generate chords').evaluate().isNotEmpty);
      await tester.tap(find.text('Generate chords'));
      await _until(tester, () => f.calls.any((c) => c.method == 'POST'));
      expect(f.calls.map((c) => c.method), ['GET', 'GET', 'POST']);
      expect(f.calls[1].queryParameters, isEmpty);
      expect(f.calls.last.data, {'source_revision': _revision});
    } finally {
      if (!gate.isCompleted) gate.complete();
      await f.close(tester);
    }
  });

  testWidgets(
      'buffering permanently retires an entered lyric GET, even after same-voice Ready',
      (tester) async {
    final f = await _Fixture.mount(tester);
    await f.start(tester);
    final voice = f.activeVoice;
    final selection = f.playback.snapshot.currentCueId!;
    final held = Completer<ResponseBody>();
    final transported = Completer<void>();
    f.respond = (request) {
      if (f.calls.length == 1) {
        return _json(_document(request, lyricStatus: 'retryable'));
      }
      if (f.calls.length == 2) {
        return held.future.whenComplete(transported.complete);
      }
      return _json(_document(request, lyricTag: 'New '));
    };
    try {
      await _open(tester);
      expect(find.text('Estimated'), findsOneWidget);
      await tester.tap(find.text('Retry lyrics'));
      await _until(tester, () => f.calls.length == 2);
      expect(f.calls.last.headers['Authorization'], 'Bearer fixture-access');
      // Observe both real pool events without painting the intervening state.
      final ordered = <VoiceEventKind>[];
      final statusSub = f.engine.pool.voiceStatusStream.listen((status) {
        final kind = status[selection];
        if (kind != null) ordered.add(kind);
      });
      try {
        voice.emitReadiness(VoiceEventKind.buffering);
        voice.emitReadiness(VoiceEventKind.ready);
        for (var turn = 0; turn < 20 && ordered.length < 2; turn++) {
          await tester.idle();
        }
        expect(ordered, [VoiceEventKind.buffering, VoiceEventKind.ready]);
      } finally {
        // The broadcast subscription unregisters synchronously.
        unawaited(statusSub.cancel());
      }
      expect(f.playback.snapshot.processingState, ProcessingState.ready);
      expect(f.playback.snapshot.currentCueId, selection);
      held.complete(_json(_document(f.calls[1], lyricTag: 'Obsolete ')));
      await _until(tester, () => transported.isCompleted);
      await _flush(tester);
      expect(find.text('Obsolete ${_lines[0]}'), findsNothing,
          reason: 'Ready must not re-admit the request that crossed Buffering');
      expect(find.text('Estimated'), findsOneWidget);
      expect(f.calls, hasLength(2),
          reason: 'Ready must not implicitly resolve lyrics');
      await tester.tap(find.text('Retry lyrics'));
      await _until(
          tester, () => find.text('New ${_lines[0]}').evaluate().isNotEmpty);
      expect(f.calls, hasLength(3));
      expect(f.activeVoice, same(voice));
      expect(voice.loads, hasLength(1));
    } finally {
      if (!held.isCompleted) held.complete(_json({}, 500));
      await f.close(tester);
    }
  });

  for (final queueNewerSeek in [false, true]) {
    testWidgets(
        'paused seek restores retained Play Along cues on ACK '
        '(${queueNewerSeek ? 'latest of two' : 'single seek'})',
        (tester) async {
      final f = await _Fixture.mount(tester);
      await f.start(tester);
      final voice = f.activeVoice;
      final source = f.playback.capturePlayAlongSource()!;
      final selection = f.playback.snapshot.currentCueId!;
      final clockTime = f.now;
      final seekCount = voice.seeks.length;
      final hold = voice.holdNextSeek();
      _SeekHold? newer;
      try {
        await _open(tester);
        expect(f.playback.snapshot.playing, isFalse);
        expect(_selectedLine(tester), _lines[0]);
        expect(find.bySemanticsLabel('Now: C'), findsOneWidget);
        final initialRequest = f.calls.single;
        expect(initialRequest.queryParameters,
            {'lyrics': 'resolve', 'source_revision': _revision});

        // The mounted lyric control enters the real queue, clock and voice pool.
        await tester.tap(find.text(_lines[1]));
        await _until(tester, () => hold.entered.isCompleted);
        expect(await hold.entered.future, 1400);
        expect(f.playback.snapshot.localPosition.inMilliseconds, 1400);
        await _emitReadiness(
            tester, f, voice, selection, VoiceEventKind.buffering);
        expect(f.playback.capturePlayAlongSource(), isNull);
        expect(find.text(_lines[1]), findsNothing);
        expect(find.bySemanticsLabel('Now: C'), findsNothing);

        if (queueNewerSeek) {
          final next = newer = voice.holdNextSeek();
          // Queue a newer ordinary seek while the first renderer ACK is held.
          await f.seek(tester, 5000);
          expect(f.playback.snapshot.localPosition.inMilliseconds, 5000);
          expect(next.entered.isCompleted, isFalse);
        }
        await _emitReadiness(tester, f, voice, selection, VoiceEventKind.ready);
        expect(f.playback.snapshot.processingState, ProcessingState.ready);
        expect(f.playback.capturePlayAlongSource(), isNull,
            reason: 'Ready is not an ACK for the pending source mapping.');
        expect(find.text(_lines[1]), findsNothing);
        expect(f.calls, [initialRequest]);

        final positionEvents = <int>[];
        final playbackEvents = <bool>[];
        final rendererEvents = <VoiceEvent>[];
        final statusCaptures = <ActivePlayAlongSource?>[];
        final positionSub = f.clock.positionMsStream.listen(positionEvents.add);
        final playbackSub = f.clock.isPlayingStream.listen(playbackEvents.add);
        final rendererSub = voice.events.listen(rendererEvents.add);
        final statusSub = f.engine.pool.voiceStatusStream.listen(
            (_) => statusCaptures.add(f.playback.capturePlayAlongSource()));
        try {
          hold.release.complete();
          final next = newer;
          if (next != null) {
            await _until(tester, () => next.entered.isCompleted);
            expect(await next.entered.future, 5000);
            expect(f.playback.capturePlayAlongSource(), isNull);
            expect(find.text(_lines[3]), findsNothing);
            expect(statusCaptures, isEmpty,
                reason: 'The older ACK must not publish mapping settlement.');
            expect(f.calls, [initialRequest]);
            next.release.complete();
          }
          // Drain ACK continuations and paint; do not tick, notify, or issue
          // another command to coax the mounted host back into admission.
          await tester.pump();
          await tester.pump();
          await tester.pump();
          final target = queueNewerSeek ? 5000 : 1400;
          expect(positionEvents, isEmpty);
          expect(playbackEvents, isEmpty);
          expect(rendererEvents, isEmpty);
          expect(f.now, clockTime);
          expect(f.playback.snapshot.playing, isFalse);
          expect(f.playback.snapshot.currentCueId, selection);
          expect(f.playback.snapshot.localPosition.inMilliseconds, target);
          expect(f.activeVoice, same(voice));
          expect(voice.loads, hasLength(1));
          expect(voice.seeks.skip(seekCount), [1400, if (queueNewerSeek) 5000]);
          expect(
              source.sameLifetime(f.playback.capturePlayAlongSource()!), isTrue,
              reason: 'The same source is recapturable after the ACK.');
          expect(_selectedLine(tester), queueNewerSeek ? _lines[3] : _lines[1],
              reason: 'Retained lyrics must return on ACK alone.');
          expect(find.bySemanticsLabel(queueNewerSeek ? 'Now: G' : 'Now: C'),
              findsOneWidget);
          expect(statusCaptures, hasLength(1));
          expect(source.sameLifetime(statusCaptures.single!), isTrue);
          expect(f.calls, [initialRequest],
              reason: 'Recover the accepted lanes without a second lookup.');
        } finally {
          // The broadcast observers have no asynchronous teardown to drain.
          unawaited(positionSub.cancel());
          unawaited(playbackSub.cancel());
          unawaited(rendererSub.cancel());
          unawaited(statusSub.cancel());
        }
      } finally {
        if (!hold.release.isCompleted) hold.release.complete();
        if (newer != null && !newer.release.isCompleted) {
          newer.release.complete();
        }
        await f.close(tester);
      }
    });
  }

  testWidgets('DJ route retires an intercepted chord submit before dispatch',
      (tester) async {
    final f = await _Fixture.mount(tester);
    await f.start(tester);
    f.respond =
        (request) => _json(_document(request, chordStatus: 'not_requested'));
    await _open(tester);
    final gate = Completer<void>();
    final entered = Completer<RequestOptions>();
    final settled = Completer<DioException>();
    f.dio.interceptors
        .add(InterceptorsWrapper(onRequest: (options, handler) async {
      if (options.method == 'POST' &&
          options.path.endsWith('/play-along/chords')) {
        entered.complete(options);
        await gate.future;
      }
      handler.next(options);
    }, onError: (error, handler) {
      if (error.requestOptions.method == 'POST' &&
          error.requestOptions.path.endsWith('/play-along/chords') &&
          !settled.isCompleted) {
        settled.complete(error);
      }
      handler.next(error);
    }));
    try {
      await tester.tap(find.text('Generate chords'));
      await _until(tester, () => entered.isCompleted);
      final request = await entered.future;
      expect(request.headers['Authorization'], 'Bearer fixture-access');
      expect(f.calls.map((call) => call.method), ['GET']);
      final source = f.playback.capturePlayAlongSource()!;

      var drewFrame = false;
      tester.binding.addPostFrameCallback((_) => drewFrame = true);
      f.router.go('/dj');
      await tester.idle(); // Accept the route without allocating DJ voices.
      expect(f.router.routerDelegate.currentConfiguration.uri.path, '/dj');
      expect(source.isCurrent, isTrue,
          reason: 'Only the UI route guard changed.');
      gate.complete();
      for (var turn = 0; turn < 20 && !settled.isCompleted; turn++) {
        await tester.idle();
      }
      expect(settled.isCompleted, isTrue,
          reason:
              'The intercepted POST must be refused while /dj owns routing');
      final refusal = await settled.future;
      expect(refusal.requestOptions, same(request));
      expect(refusal.type, DioExceptionType.cancel);
      expect(refusal.message, 'Authentication session changed before dispatch');
      expect(f.router.routerDelegate.currentConfiguration.uri.path, '/dj');
      expect(drewFrame, isFalse);
      expect(find.byType(DjScreen), findsNothing);
      expect(f.calls.map((call) => call.method), ['GET']);

      f.router.go('/library');
      await _flush(tester);
      expect(find.byType(DjScreen), findsNothing);
      expect(_panel, findsNothing);
      expect(f.calls.map((call) => call.method), ['GET']);
    } finally {
      if (!gate.isCompleted) gate.complete();
      f.router.go('/library');
      await f.close(tester);
    }
  });

  for (final (lane, oldCue, oldTarget) in [
    ('lyric', () => find.text(_lines[1]), 1400),
    ('chord', () => find.bySemanticsLabel('Next: G'), 5000),
  ]) {
    testWidgets(
        'later slider supersedes queued $lane cue after pointer release',
        (tester) async {
      final f = await _Fixture.mount(tester);
      await f.start(tester);
      await _whilePumping(tester, f.playback.play());
      await _open(tester);
      final voice = f.activeVoice;
      final held = voice.holdNextPause();
      final pausing = f.playback.pause();
      try {
        await _until(tester, () => held.entered.isCompleted);
        expect(f.playback.snapshot.currentMediaItem?.id, '42');
        final before = voice.seeks.length;
        await tester.tap(oldCue());
        await tester.pump();
        final dragging = await _dragSlider(tester);
        expect(dragging.target, isNot(oldTarget));
        await dragging.gesture.up();
        await tester.pump();
        expect(voice.seeks.skip(before), isEmpty,
            reason: 'Both commands must be queued behind Pause');
        final drained = f.playback.setShuffleEnabled(f.playback.shuffleEnabled);
        held.release.complete();
        await _whilePumping(tester, pausing);
        await _whilePumping(tester, drained);
        await _flush(tester);
        expect(voice.seeks.skip(before), [dragging.target],
            reason:
                'Only the newer slider target can reach the canonical voice');
        expect(
            f.playback.snapshot.localPosition.inMilliseconds, dragging.target);
        expect(f.playback.snapshot.playing, isFalse);
        expect(voice.isPlaying, isFalse,
            reason: 'The earlier pause remains effective');
        expect(f.calls, hasLength(1));
        // Positive control: an unsuperseded cue on this same occurrence still commits.
        expect(find.text('Estimated'), findsOneWidget);
        final cue = find.bySemanticsLabel('Next: F');
        expect(cue.hitTestable(), findsOneWidget);
        await tester.tap(cue);
        await _until(tester,
            () => f.playback.snapshot.localPosition.inMilliseconds == 17500);
        expect(voice.seeks.skip(before), [dragging.target, 17500]);
      } finally {
        if (!held.release.isCompleted) held.release.complete();
        await f.close(tester);
      }
    });
  }

  testWidgets('latest lyric or chord tap wins before the command lane opens',
      (tester) async {
    final f = await _Fixture.mount(tester);
    await f.start(tester);
    await _whilePumping(tester, f.playback.play());
    await _open(tester);
    final voice = f.activeVoice;
    final held = voice.holdNextPause();
    final pausing = f.playback.pause();
    try {
      await _until(tester, () => held.entered.isCompleted);
      final before = voice.seeks.length;
      await tester.tap(find.text(_lines[1]));
      await tester.pump();
      await tester.tap(find.bySemanticsLabel('Next: G'));
      await tester.pump();
      expect(voice.seeks.skip(before), isEmpty);
      final drained = f.playback.setShuffleEnabled(f.playback.shuffleEnabled);
      held.release.complete();
      await _whilePumping(tester, pausing);
      await _whilePumping(tester, drained);
      expect(voice.seeks.skip(before), [5000]);
      expect(f.playback.position, const Duration(seconds: 5));
      expect(voice.isPlaying, isFalse);
      expect(f.calls, hasLength(1));
    } finally {
      if (!held.release.isCompleted) held.release.complete();
      await f.close(tester);
    }
  });

  for (final (scenario, decoded, ordinary, canSeek) in [
    ('unknown decoded extent', null, 24000, false),
    ('exact decoded end', 5000, 24000, false),
    ('exact ordinary end', 24000, 5000, false),
    ('strictly inside both ends', 5001, 6000, true),
  ]) {
    testWidgets('chord action respects $scenario even with a longer chart',
        (tester) async {
      final f = await _Fixture.mount(tester, firstTrackDurationMs: ordinary)
        ..decodedDurationMs = decoded;
      try {
        await f.start(tester);
        await _open(tester);
        expect(f.activeVoice.currentDurationMs, decoded);
        expect(f.playback.snapshot.localDuration.inMilliseconds, ordinary);
        final next = find.bySemanticsLabel('Next: G');
        expect(next.hitTestable(), findsOneWidget,
            reason: 'The estimate must still render outside the seek range');
        final tap = find.descendant(of: next, matching: find.byType(InkWell));
        expect(tester.widget<InkWell>(tap).onTap != null, canSeek);
        expect(tester.widget<Semantics>(next).properties.button, canSeek);
        final before = f.seeks.length;
        await tester.tap(next);
        await tester.pump();
        await _whilePumping(
            tester, f.playback.setShuffleEnabled(f.playback.shuffleEnabled));
        expect(f.seeks.skip(before), [if (canSeek) 5000]);
        expect(f.playback.position.inMilliseconds, canSeek ? 5000 : 0);
      } finally {
        await f.close(tester);
      }
    });
  }

  for (final (scenario, decoded, ordinary, canSeek) in [
    ('decoded end', 5600, 24000, false),
    ('ordinary end', 24000, 5600, false),
    ('strictly inside but with a lyric tail', 5601, 6000, true),
    ('unknown decoded extent', null, 24000, false),
  ]) {
    testWidgets('lyric action respects $scenario without hiding the row',
        (tester) async {
      final f = await _Fixture.mount(tester, firstTrackDurationMs: ordinary)
        ..decodedDurationMs = decoded;
      try {
        await f.start(tester);
        await _open(tester);
        final before = f.seeks.length;
        final lyric = find.bySemanticsLabel('${_lines[4]}, 0:05');
        await tester.ensureVisible(lyric);
        await tester.pump();
        expect(lyric.hitTestable(), findsOneWidget);
        final row = tester.widget<Semantics>(lyric);
        final tap = find.descendant(of: lyric, matching: find.byType(InkWell));
        expect(tester.widget<InkWell>(tap).onTap != null, canSeek);
        expect(row.properties.button, canSeek);
        await tester.tap(lyric);
        await tester.pump();
        await _whilePumping(
            tester, f.playback.setShuffleEnabled(f.playback.shuffleEnabled));
        await _flush(tester);
        expect(f.seeks.skip(before), [if (canSeek) 5600]);
        expect(f.playback.position.inMilliseconds, canSeek ? 5600 : 0);
        if (canSeek) {
          expect(_selectedLine(tester), _lines[4]);
        } else if (decoded == null) {
          // Following still uses the accepted clock and can focus the region
          // rather than pretending its current read-only row is actionable.
          await tester.sendEventToBinding(PointerScrollEvent(
            kind: PointerDeviceKind.mouse,
            position: tester.getCenter(_lyricsScroll),
            scrollDelta: const Offset(0, 350),
          ));
          await tester.pump();
          final follow = find.text('Follow playback');
          expect(follow, findsOneWidget);
          await tester.tap(follow);
          await tester.pump();
          await tester.pump();
          expect(_selectedLine(tester), _lines[0]);
          expect(FocusManager.instance.primaryFocus?.debugLabel,
              'Play Along lyrics');
          expect(f.seeks, hasLength(before));
        } else {
          // The earlier cue starts inside the intersection and still seeks.
          final earlier = find.bySemanticsLabel('${_lines[3]}, 0:04');
          await tester.ensureVisible(earlier);
          await tester.pump();
          await tester.tap(earlier);
          await _until(
              tester, () => f.playback.position.inMilliseconds == 4200);
          expect(f.seeks.skip(before), [4200]);
        }
        expect(f.calls, hasLength(1));
      } finally {
        await f.close(tester);
      }
    });
  }

  testWidgets('queued chord rechecks decoded bounds at lane admission',
      (tester) async {
    final f = await _Fixture.mount(tester);
    await f.start(tester);
    await _whilePumping(tester, f.playback.play());
    await _open(tester);
    final voice = f.activeVoice;
    final held = voice.holdNextPause();
    final pausing = f.playback.pause();
    try {
      await _until(tester, () => held.entered.isCompleted);
      final before = voice.seeks.length;
      final next = find.bySemanticsLabel('Next: G');
      expect(tester.widget<Semantics>(next).properties.button, isTrue);
      await tester.tap(next);
      await tester.pump();
      expect(voice.seeks.skip(before), isEmpty);
      voice.reportedDurationMs = 5000;
      final drained = f.playback.setShuffleEnabled(f.playback.shuffleEnabled);
      held.release.complete();
      await _whilePumping(tester, pausing);
      await _whilePumping(tester, drained);
      expect(voice.seeks.skip(before), isEmpty);
    } finally {
      if (!held.release.isCompleted) held.release.complete();
      await f.close(tester);
    }
  });

  for (final scenario in ['replacement', 'lane selection', 'current']) {
    testWidgets('held signed refresh respects $scenario before Queue mutation',
        (tester) async {
      final f = await _Fixture.mount(tester)
        ..urlLifetime = const Duration(seconds: 30);
      await f.start(tester);
      final voice = f.activeVoice;
      final before = f.playback.sessionGeneration;
      final selected = f.playback.snapshot.currentCueId;
      final initialQueue = f.playback.queue;
      final reply = Completer<ResponseBody>();
      final entered = Completer<RequestOptions>();
      final responseConsumed = Completer<void>();
      f.respondUrls = (request) {
        final ids = (request.data['trackIds'] as List).cast<int>();
        if (ids.length != 1 || ids.single != 42) return null;
        entered.complete(request);
        return reply.future;
      };
      f.dio.interceptors.add(InterceptorsWrapper(onResponse: (response, next) {
        final data = response.data;
        if (data is Map &&
            (data['urls'] as List?)?.any(
                    (url) => url['url'].toString().contains('/renewed-42')) ==
                true) {
          responseConsumed.complete();
        }
        next.next(response);
      }));
      final hold = scenario == 'lane selection' ? voice.holdNextPause() : null;
      final pausing = hold == null ? null : f.playback.pause();
      try {
        if (hold != null) {
          await _until(tester, () => hold.entered.isCompleted);
        }
        final playing = f.playback.play();
        await _until(tester, () => entered.isCompleted);
        expect((await entered.future).headers['Authorization'],
            'Bearer fixture-access');
        expect(f.playback.queue, same(initialQueue));
        expect(f.playback.snapshot.currentCueId, selected);
        Future<void>? removal;
        if (scenario == 'replacement') {
          f.urlLifetime = const Duration(hours: 1);
          await _whilePumping(tester, f.playback.playQueue([_tracks[1]]));
          expect(f.playback.currentItem?.id, '43');
          expect(f.playback.snapshot.playing, isTrue);
        } else if (scenario == 'lane selection') {
          removal = f.playback.removeFromQueue(0);
        }
        final queueBeforeReply = f.playback.queue;
        final generationBeforeReply = f.playback.sessionGeneration;
        final playCount = f.voices.fold(0, (sum, voice) => sum + voice.plays);
        reply.complete(f.urlReply([42], prefix: 'renewed'));
        await _until(tester, () => responseConsumed.isCompleted);
        if (hold != null) {
          expect(f.playback.queue, same(initialQueue));
          expect(f.playback.snapshot.currentCueId, selected);
          final drained =
              f.playback.setShuffleEnabled(f.playback.shuffleEnabled);
          hold.release.complete();
          await _whilePumping(tester, pausing!);
          await _whilePumping(tester, removal!);
          await _whilePumping(tester, drained);
        }
        await _whilePumping(tester, playing);
        final renewedLoads = f.voices
            .expand((voice) => voice.loads)
            .where((uri) => uri.path == '/renewed-42');
        if (scenario == 'current') {
          expect(f.playback.sessionGeneration, before + 1);
          expect(f.playback.snapshot.currentCueId, selected);
          expect(f.playback.currentItem?.id, '42');
          expect(f.playback.snapshot.playing, isTrue);
          expect(renewedLoads, hasLength(1));
        } else {
          expect(f.playback.sessionGeneration, generationBeforeReply,
              reason: 'Stale refresh must never install its captured Queue');
          expect(f.playback.currentItem?.id, '43');
          if (scenario == 'replacement') {
            expect(f.playback.queue, same(queueBeforeReply));
            expect(f.playback.snapshot.playing, isTrue);
          } else {
            expect(f.playback.queue.map((item) => item.id),
                initialQueue.skip(1).map((item) => item.id));
            expect(f.playback.snapshot.playing, isFalse);
          }
          expect(renewedLoads, isEmpty);
          expect(
              f.voices.fold(0, (sum, voice) => sum + voice.plays), playCount);
        }
      } finally {
        if (!reply.isCompleted) reply.complete(f.urlReply([42]));
        if (hold != null && !hold.release.isCompleted) hold.release.complete();
        await f.close(tester);
      }
    });
  }

  for (final complete in [true, false]) {
    final scenario = complete ? 'complete fresh timing' : 'borrowed old timing';
    testWidgets('Queue analysis projection echo: $scenario', (tester) async {
      final f = await _Fixture.mount(tester, withQueueProvider: true)
        ..decodedDurationMs = 90000;
      const trackId = '/tracks/42/analysis';
      Map<String, dynamic> wireWithGrid(int anchor, List<int> beats) {
        final wire = jsonDecode(
            File('test/fixtures/queue_analysis_request_custody/get.json')
                .readAsStringSync()) as Map<String, dynamic>;
        for (final key in ['summary', 'effective_timing']) {
          wire[key]['beat_grid']['offset_ms'] = anchor;
          wire[key]['beat_grid']['beats_ms'] = beats;
        }
        wire['summary']['waveform']['duration_ms'] = 90000;
        return wire;
      }

      const initialAnchor = 80;
      const freshAnchor = 215;
      final initialBeats = List.generate(145, (i) => initialAnchor + 500 * i);
      final freshBeats = List.generate(145, (i) => freshAnchor + 500 * i);
      final initialWire = wireWithGrid(initialAnchor, initialBeats);
      final detail = _json(initialWire);
      final freshResponse = complete
          ? _json(wireWithGrid(freshAnchor, freshBeats))
          : _json({
              ...initialWire,
              'summary': {
                'key': {'value': 'C minor', 'confidence': 0.99},
              },
              'effective_timing': <String, Object?>{},
            });
      final entered = Completer<RequestOptions>();
      final result = Completer<ResponseBody>();
      var requests = 0;
      f.respondAnalysis = (request) {
        if (request.path != trackId) throw StateError(request.path);
        if (++requests == 1) return detail;
        if (requests != 2) throw StateError('Unexpected extra analysis GET');
        entered.complete(request);
        return result.future;
      };

      try {
        await f.start(tester);
        final a = {..._tracks[0], 'duration': 90};
        await _whilePumping(tester, f.playback.playQueue([a, a]));
        await _whilePumping(tester, f.playback.pause());
        final ids = f.playback.snapshot.cues.map((c) => c.queueItemId).toList();
        f.router.go('/queue');
        await _flush(tester);
        await tester.tap(find.text('Timeline'));
        final timeline = find.byType(StackedWaveformTimeline);
        await _until(
            tester, () => _originBpm(f, 0) == 120 && _originBpm(f, 1) == 120);
        final incumbent = f.playback.queue.first;
        final compact = trackAnalysisFromTrackJson({...incumbent.extras!})!;
        List<int> bounded(List<int> beats) => [
              ...beats.take(64),
              ...beats.skip(beats.length - 64),
            ];
        expect(compact.effectiveTiming.beatGrid?.offsetMs, initialAnchor);
        expect(
            compact.effectiveTiming.beatGrid?.beatsMs, bounded(initialBeats));
        expect(compact.summary?.waveform?.peaks ?? const <double>[], isEmpty);
        expect(compact.overrideRevision, 0);

        await _whilePumping(
            tester, f.playback.removeFromQueueByQueueItemId(ids.last));
        // Keep the installed echo, but revoke its signed auth before resolving
        // the replacement. The fresh GET may update only the new binding.
        await f.storage.saveTokens(
            accessToken: 'replacement-access',
            refreshToken: 'replacement-refresh');
        await _whilePumping(tester, f.playback.enqueue(a));
        await _whilePumping(tester, f.playback.skipToIndex(1));
        await _whilePumping(tester, f.playback.pause());
        await _flush(tester);
        final view = tester.widget<StackedWaveformTimeline>(timeline);
        expect(view.currentTrack.queueItemId, isNot(ids.last));
        expect(view.previousTrack?.queueItemId, ids.first);
        expect(f.playback.queue.first, same(incumbent));
        expect(_originBinding(f, 0), _revision);
        expect(_originBinding(f, 1), _revision);
        expect(signedSourceBindingForItem(incumbent)?.authScope.isCurrent,
            isFalse);
        expect(
            signedSourceBindingForItem(f.playback.queue[1])
                ?.authScope
                .isCurrent,
            isTrue);
        expect(_originBpm(f, 1), isNull,
            reason: 'old cache cannot fill the replacement');
        expect(requests, 1);

        expect(MediaQuery.sizeOf(tester.element(timeline)).width,
            greaterThanOrEqualTo(960));
        expect(view.currentTrack.playbackTrackId, '42');
        view.onEditAnalysis!(view.currentTrack);
        await _awaitAnalysisRequest(tester, () => entered.isCompleted);
        final request = await entered.future;
        expect(request.method, 'GET');
        expect(request.path, trackId);
        expect(request.headers['Authorization'], 'Bearer replacement-access');
        expect(request.queryParameters, isEmpty);
        expect(_originBpm(f, 1), isNull, reason: 'the fresh GET is still held');
        expect(f.playback.timelineModel.clips[1].tempo.beatsMs, isEmpty);
        expect(f.playback.queue.first, same(incumbent),
            reason: 'keep the actual old echo');
        result.complete(freshResponse);
        final dialog =
            find.byKey(const ValueKey('analysis_correction_desktop_dialog'));
        await _until(tester, () => dialog.evaluate().isNotEmpty);
        await _flush(tester);
        final accepted = tester
            .widget<StackedWaveformTimeline>(timeline)
            .currentTrack
            .analysis!;
        expect(accepted.overrideRevision, compact.overrideRevision);
        expect(accepted.summary?.waveform?.peaks, isNotEmpty);
        if (!complete) {
          expect(accepted.summary?.key?.value, 'C minor');
          expect(accepted.effectiveTiming.beatGrid?.beatsMs, initialBeats,
              reason: 'the cache view retained older detailed timing');
        }
        expect(f.playback.queue.first, same(incumbent));
        expect(_originBpm(f, 0), 120);
        expect(f.playback.timelineModel.clips[0].tempo.beatGridOffsetMs,
            initialAnchor);
        expect(f.playback.timelineModel.clips[0].tempo.beatsMs,
            bounded(initialBeats));
        expect(_originBpm(f, 1), complete ? 120 : isNull,
            reason:
                'only independently supplied fresh timing can reach the new occurrence');
        expect(f.playback.timelineModel.clips[1].tempo.beatGridOffsetMs,
            complete ? freshAnchor : isNull);
        final replacement = f.playback.queue[1];
        final installed = trackAnalysisFromTrackJson({...replacement.extras!});
        expect(f.playback.snapshot.cues.map((cue) => cue.queueItemId),
            [ids.first, view.currentTrack.queueItemId]);
        if (complete) {
          expect(accepted.effectiveTiming.beatGrid?.offsetMs, freshAnchor);
          expect(accepted.effectiveTiming.beatGrid?.beatsMs, freshBeats);
          expect(f.playback.timelineModel.clips[1].tempo.beatsMs,
              bounded(freshBeats));
          expect(installed?.effectiveTiming.beatGrid?.offsetMs, freshAnchor);
          expect(installed?.effectiveTiming.beatGrid?.beatsMs,
              bounded(freshBeats));
        } else {
          expect(f.playback.timelineModel.clips[1].tempo.beatsMs, isEmpty);
          expect(installed?.effectiveTiming.beatGrid, isNull);
        }
        expect(requests, 2);
      } finally {
        if (!result.isCompleted) result.complete(freshResponse);
        await f.close(tester);
      }
    });
  }

  for (final scenario in [
    'GET held across synthetic changed rendition',
    'GET held across same rendition URL',
    'GET held across legacy URL',
    'GET held across occurrence removal and reinsertion',
    'GET held across auth retirement',
    'GET held across playback account retirement',
    'fresh GET after synthetic changed rendition',
    'PATCH clear held across synthetic changed rendition',
    'fresh manual PATCH after synthetic changed rendition',
  ]) {
    testWidgets('Queue analysis request custody: $scenario', (tester) async {
      final f = await _Fixture.mount(tester, withQueueProvider: true)
        ..urlLifetime = const Duration(seconds: 30);
      final occurrence = scenario.contains('occurrence removal');
      final authRetires = scenario.contains('auth retirement');
      final accountRetires = scenario.contains('account retirement');
      final legacy = scenario.contains('legacy') || authRetires;
      if (legacy) f.revision = null;
      final fresh = scenario.startsWith('fresh');
      final clear = scenario.startsWith('PATCH clear');
      final write = clear || scenario.contains('manual PATCH');
      final changed = scenario.contains('changed rendition');

      final reply = Completer<ResponseBody>();
      final entered = Completer<RequestOptions>();
      final observed = Completer<void>();
      f.api.observeNextAnalysis = observed;
      final response = _originWire(clear
          ? 'clear'
          : write
              ? 'manual'
              : 'get');
      f.respondAnalysis = (request) {
        if (request.path == '/tracks/42/analysis') {
          if (write) return _originWire(clear ? 'manual' : 'get');
          if ((authRetires || accountRetires) && entered.isCompleted) {
            return _json({
              'error': {'code': 'ANALYSIS_NOT_FOUND'}
            }, 404);
          }
          if (!entered.isCompleted) entered.complete(request);
          return reply.future;
        }
        if (request.path == '/tracks/42/analysis/overrides' && write) {
          entered.complete(request);
          return reply.future;
        }
        if (request.path == '/tracks/43/analysis') {
          return _json({
            'error': {'code': 'ANALYSIS_NOT_FOUND'}
          }, 404);
        }
        throw StateError(
            'Unexpected analysis request ${request.method} ${request.path}');
      };
      try {
        await f.start(tester);
        final a = {..._tracks[0], 'duration': 24};
        final b = {..._tracks[1], 'duration': 24};
        await _whilePumping(
            tester, f.playback.playQueue([a, b, a], startIndex: 2));
        await _whilePumping(tester, f.playback.pause());
        final occurrenceIds =
            f.playback.snapshot.cues.map((c) => c.queueItemId).toList();
        expect(occurrenceIds.toSet(), hasLength(3));
        expect(f.playback.snapshot.currentQueueIndex, 2);
        expect(f.playback.queue.map((item) => item.id), ['42', '43', '42']);
        expect(_originBinding(f, 0), legacy ? null : _revision);
        expect(_originBinding(f, 2), legacy ? null : _revision);
        expect(_originBpm(f, 2), isNull);
        expect(entered.isCompleted, isFalse);
        f.router.go('/queue');
        await _flush(tester);
        expect(find.byType(QueueScreen), findsOneWidget);
        final renewals = <RequestOptions>[];
        Future<void> renew() async {
          if (changed) f.revision = _lyricRevision;
          f.urlLifetime = const Duration(hours: 1);
          f.respondUrls = (request) {
            renewals.add(request);
            return f.urlReply([42], prefix: 'renewed');
          };
          await _whilePumping(
              tester, _routedTransport(tester, f, CommandId.play));
          expect(renewals.single.data['trackIds'], [42]);
          expect(renewals.single.headers['Authorization'],
              'Bearer fixture-access');
          expect(Uri.parse(f.playback.queue[2].extras!['url'] as String).path,
              '/renewed-42');
          expect(Uri.parse(f.playback.queue[0].extras!['url'] as String).path,
              '/immutable-42');
          expect(
              _originBinding(f, 2),
              changed
                  ? _lyricRevision
                  : legacy
                      ? null
                      : _revision);
          expect(_originBinding(f, 0), legacy ? null : _revision);
          expect(f.playback.snapshot.cues.map((c) => c.queueItemId),
              occurrenceIds);
          await _whilePumping(tester, f.playback.pause());
        }

        if (fresh) await renew();
        // Reproduce a real Timeline subscription, not a direct store update.
        await tester.tap(find.text('Timeline'));
        await _flush(tester);
        final timeline = find.byType(StackedWaveformTimeline);
        expect(timeline, findsOneWidget);
        if (write) {
          final target = tester.widget<StackedWaveformTimeline>(timeline);
          expect(target.currentTrack.queueItemId, occurrenceIds.last);
          // Invoke the mounted Timeline's analysis action, without depending
          // on viewport placement of its popup menu.
          target.onEditAnalysis!(target.currentTrack);
          final dialog =
              find.byKey(const ValueKey('analysis_correction_desktop_dialog'));
          await _until(tester, () => dialog.evaluate().isNotEmpty);
          if (clear) {
            await tester
                .tap(find.byKey(const ValueKey('analysis_correction_reset')));
          } else {
            await tester.enterText(
                find.byKey(const ValueKey('analysis_correction_bpm')),
                '141.18');
          }
          final save = find.byKey(const ValueKey('analysis_correction_save'));
          tester.widget<FilledButton>(save).onPressed!();
          await _awaitAnalysisRequest(tester, () => entered.isCompleted);
          expect(dialog, findsOneWidget);
          final request = await entered.future;
          expect(request.method, 'PATCH');
          expect(request.path, '/tracks/42/analysis/overrides');
          expect(request.data['expected_revision'], clear ? 1 : 0);
          expect(request.data['timing_mutation'], clear ? 'clear' : 'replace');
          if (!clear) {
            expect(
                request.data['overrides']['manual_timing_v2']['bpm'], 141.18);
            expect(
                request.data['overrides']['manual_timing_v2']['beat_anchor_ms'],
                80);
          }
          expect(_originBpm(f, 2), clear ? 141.18 : 120);
        } else {
          await _awaitAnalysisRequest(tester, () => entered.isCompleted);
          final request = await entered.future;
          expect(request.method, 'GET');
          expect(request.path, '/tracks/42/analysis');
          expect(request.data, isNull);
          expect(_originBpm(f, 2), isNull);
        }
        expect((await entered.future).headers['Authorization'],
            'Bearer fixture-access');
        expect((await entered.future).queryParameters, isEmpty);
        var expectedOccurrences = occurrenceIds;
        if (occurrence) {
          // Keep track 42's real hydration claim continuously armed while
          // removing its other, independently captured occurrence.
          await _whilePumping(tester, f.playback.skipToIndex(0));
          await _whilePumping(
              tester,
              f.playback.removeFromQueueByQueueItemId(
                occurrenceIds.last,
              ));
          await _whilePumping(tester, f.playback.enqueue(a));
          await _whilePumping(tester, f.playback.reorderPlaybackQueue(1, 2));
          await _whilePumping(tester, f.playback.skipToIndex(2));
          await _whilePumping(tester, f.playback.pause());
          expectedOccurrences =
              f.playback.snapshot.cues.map((c) => c.queueItemId).toList();
          expect(expectedOccurrences.take(2), occurrenceIds.take(2));
          expect(expectedOccurrences.last, isNot(occurrenceIds.last));
          expect(_originBinding(f, 2), _revision);
        } else if (accountRetires) {
          await _whilePumping(tester, f.playback.retireAccount());
          await f.storage.saveTokens(
              accessToken: 'replacement-access',
              refreshToken: 'replacement-refresh');
          await _whilePumping(
              tester, f.playback.playQueue([a, b, a], startIndex: 2));
          await _whilePumping(tester, f.playback.pause());
          expectedOccurrences =
              f.playback.snapshot.cues.map((c) => c.queueItemId).toList();
        } else if (authRetires) {
          // Revoke the request's auth while the legacy Queue still has no
          // descriptor binding to revoke. Auth intent is synchronous; Queue
          // retirement can settle later on its own transport lane.
          await f.storage.saveTokens(
              accessToken: 'replacement-access',
              refreshToken: 'replacement-refresh');
        } else if (!fresh) {
          await renew();
        }
        expect(reply.isCompleted, isFalse);
        if (!write) expect(_originBpm(f, 2), isNull);
        if (clear) expect(_originBpm(f, 2), isNot(120));
        if (write && !clear) expect(_originBpm(f, 2), isNot(141.18));
        reply.complete(response);
        final acceptedBpm = write && !clear ? 141.18 : 120;
        // Sibling acceptance is a positive completion witness for the held
        // response even when the independently renewed occurrence must refuse.
        if (authRetires || accountRetires) {
          expect(f.api.observeNextAnalysis, isNull);
          await _until(tester, () => observed.isCompleted);
          await _flush(tester);
          expect(_originBpm(f, 0), isNull,
              reason: 'auth/account retirement disqualifies every old target');
        } else {
          await _until(tester, () => _originBpm(f, 0) == acceptedBpm);
        }
        if (write) {
          final dialog =
              find.byKey(const ValueKey('analysis_correction_desktop_dialog'));
          await _until(tester, () => dialog.evaluate().isEmpty);
          final track =
              tester.widget<StackedWaveformTimeline>(timeline).currentTrack;
          expect(track.analysis?.overrideRevision, clear ? 2 : 1);
        }
        expect(_originBpm(f, 1), isNull);
        expect(f.playback.snapshot.cues.map((c) => c.queueItemId),
            expectedOccurrences);
        final renewedBpm = _originBpm(f, 2);
        final incumbentBpm = _originBpm(f, 0);
        final renewedAnchor =
            f.playback.timelineModel.clips[2].tempo.beatGridOffsetMs;
        debugPrint(
            'ORIGIN $scenario: siblingBpm=$incumbentBpm renewedBpm=$renewedBpm renewedAnchor=$renewedAnchor');
        if ((changed && !fresh) ||
            occurrence ||
            authRetires ||
            accountRetires) {
          expect(renewedBpm, isNull,
              reason:
                  'the old request must not install timing on a different target');
          expect(renewedAnchor, isNull);
        } else {
          expect(renewedBpm, acceptedBpm);
          expect(renewedAnchor, 80);
        }
        if (changed && !fresh) {
          // Project the sibling's installed compact MediaItem back through
          // the mounted store, then select the refused target again. Neither
          // the cache read nor this playback echo gets new recipients.
          await _whilePumping(tester, f.playback.skipToIndex(0));
          await _whilePumping(tester, f.playback.pause());
          await _flush(tester);
          await _whilePumping(tester, f.playback.skipToIndex(2));
          await _whilePumping(tester, f.playback.pause());
          await _flush(tester);
          expect(_originBpm(f, 0), acceptedBpm);
          expect(_originBpm(f, 2), isNull);
          expect(
              f.playback.timelineModel.clips[2].tempo.beatGridOffsetMs, isNull);
        }
      } finally {
        if (!reply.isCompleted) reply.complete(response);
        await f.close(tester);
      }
    });
  }

  for (final scenario in [
    'renewal first',
    'analysis first',
    'different source revision',
    'analysis first, different revision',
    'analysis first, legacy unbound',
    'renewal first, legacy unbound',
    'authored geometry',
    'retired account',
    'retired signed scope',
    'newer Pause',
  ]) {
    testWidgets('signed renewal and Queue analysis: $scenario', (tester) async {
      final f = await _Fixture.mount(tester)
        ..urlLifetime = const Duration(seconds: 30);
      final legacy = scenario.endsWith('legacy unbound');
      final authored = scenario == 'authored geometry';
      final crossed = scenario == 'analysis first, different revision';
      final richAnalysis = crossed ||
          authored ||
          legacy ||
          scenario == 'analysis first' ||
          scenario == 'renewal first';
      final changedSource =
          scenario == 'different source revision' || crossed || authored;
      if (legacy) f.revision = null;
      final entered = Completer<RequestOptions>();
      final reply = Completer<ResponseBody>();
      final responseDecoded = Completer<void>();
      _PauseHold? hold;
      StreamSubscription<PlaybackSnapshot>? subscription;
      try {
        await f.start(tester);
        final a = {..._tracks[0], 'duration': 24};
        final b = {..._tracks[1], 'duration': 24};
        await _whilePumping(
            tester, f.playback.playQueue([a, b, a], startIndex: 2));
        final analysis = richAnalysis
            ? TrackAnalysis(
                status: TrackAnalysisStatus.analyzed,
                updatedAt: DateTime.utc(2035, 2, 3),
                summary: const TrackAnalysisSummary(
                  bpm: AnalysisValue(value: 120, confidence: 0.99),
                  key: AnalysisValue(value: 'C major'),
                  beatGrid: BeatGridSummary(
                    bpm: 120,
                    offsetMs: 80,
                    beatsMs: [80, 580, 1080, 1580, 2080],
                  ),
                ),
              )
            : const TrackAnalysis(status: TrackAnalysisStatus.pending);
        Future<void> updateAnalysis() =>
            f.playback.refreshTrackAnalysis('42', analysis);
        final status = analysis.status.name;
        if (authored) {
          await _whilePumping(tester, updateAnalysis());
          await _whilePumping(tester, f.playback.setQueueTrimStartMs(2, 700));
          await _whilePumping(tester, f.playback.setQueueTrimEndMs(2, 23000));
        }
        await f.seek(tester, 2400);
        final initial = f.playback.snapshot;
        final initialQueue = f.playback.queue;
        final initialGeneration = f.playback.sessionGeneration;
        final initialBinding = signedSourceBindingForItem(initialQueue[2]);
        expect(initialBinding?.sourceRevision, legacy ? null : _revision);
        final occurrenceIds =
            initial.cues.map((cue) => cue.queueItemId).toList();
        expect(occurrenceIds.toSet(), hasLength(3));
        expect(initial.currentQueueIndex, 2);
        expect(initialQueue.map((item) => item.id), ['42', '43', '42']);
        expect(initialQueue[2].extras?['analysisStatus'],
            authored ? status : null);
        if (authored) {
          expect(initial.cues.last.sourceStart.inMilliseconds, 700);
          expect(initial.cues.last.sourceEnd.inMilliseconds, 23000);
          expect(initial.cues.last.tempo.nativeBpm, 120);
        }
        final playCount = f.voices.fold(0, (sum, voice) => sum + voice.plays);

        f.respondUrls = (request) {
          entered.complete(request);
          return reply.future;
        };
        f.dio.interceptors
            .add(InterceptorsWrapper(onResponse: (response, next) {
          if (response.requestOptions.path == '/playback/urls') {
            responseDecoded.complete();
          }
          next.next(response);
        }));
        final pathAndAnalysis = <(String, Object?)>[];
        Future<void>? newerPause;
        subscription = f.playback.snapshotStream.listen((snapshot) {
          final extras = snapshot.currentMediaItem?.extras;
          final url = extras?['url'];
          if (url is! String) return;
          final observation = (Uri.parse(url).path, extras?['analysisStatus']);
          if (pathAndAnalysis.lastOrNull != observation) {
            pathAndAnalysis.add(observation);
          }
          if (scenario == 'newer Pause' && observation.$1 == '/renewed-42') {
            newerPause ??= f.playback.pause();
          }
        });
        final waiting = hold = f.activeVoice.holdNextPause();
        final pausing = f.playback.pause();
        await _until(tester, () => waiting.entered.isCompleted);
        final context = tester
            .element(find.byKey(const ValueKey('soundq_desktop_command_row')));
        final playing = context
            .read<CommandRegistry>()[CommandId.play]
            .execute(CommandContext(playbackState: f.playback));
        await _until(tester, () => entered.isCompleted);
        final request = await entered.future;
        expect(request.headers['Authorization'], 'Bearer fixture-access');
        expect(request.data['trackIds'], [42]);

        final reverse = scenario.startsWith('analysis first');
        Future<void>? updating = reverse ? updateAnalysis() : null;
        f.urlLifetime = const Duration(hours: 1);
        if (changedSource) {
          f.revision = _lyricRevision;
        }
        reply.complete(f.urlReply([42], prefix: 'renewed'));
        await _until(tester, () => responseDecoded.isCompleted);
        // The decoded production descriptor continuation can enqueue renewal
        // while the real Pause still holds the controller lane.
        expect(waiting.release.isCompleted, isFalse);
        expect(f.playback.queue, same(initialQueue));
        expect(f.playback.sessionGeneration, initialGeneration);
        if (!authored) updating ??= updateAnalysis();
        final retirement =
            scenario == 'retired account' ? f.playback.retireAccount() : null;
        final retiresAuth =
            retirement != null || scenario == 'retired signed scope';
        if (retiresAuth) f.storage.beginAuthIntent();
        waiting.release.complete();
        await _whilePumping(tester, pausing);
        if (updating != null) await _whilePumping(tester, updating);
        await _whilePumping(tester, playing);
        if (retirement != null) {
          await _whilePumping(tester, retirement);
          expect(f.playback.queue, isEmpty);
        }
        if (retiresAuth) {
          expect(pathAndAnalysis, [('/immutable-42', null)]);
          expect(initialBinding!.authScope.isCurrent, isFalse);
          if (retirement == null) {
            expect(f.playback.queue, same(initialQueue));
            expect(f.playback.sessionGeneration, initialGeneration);
            expect(f.playback.snapshot.playing, isFalse);
          }
        } else {
          if (scenario == 'newer Pause') {
            expect(newerPause, isNotNull);
            await _whilePumping(tester, newerPause!);
          }
          final after = f.playback.snapshot;
          final receivesAnalysis = !changedSource && (!legacy || reverse);
          if (richAnalysis) {
            final duplicate = after.cues.first;
            final selected = after.cues.last;
            expect(duplicate.tempo.nativeBpm, 120);
            expect(duplicate.tempo.beatsMs, [80, 580, 1080, 1580, 2080]);
            expect(duplicate.tempo.musicalKey, 'C major');
            expect(selected.mediaItem.extras?['analysisSummary'],
                receivesAnalysis ? isNotNull : isNull);
            expect(
                selected.mediaItem.extras?['analysisUpdatedAt'],
                receivesAnalysis
                    ? analysis.updatedAt!.toIso8601String()
                    : null);
            expect(selected.tempo.nativeBpm, receivesAnalysis ? 120 : null);
            expect(selected.tempo.beatsMs,
                receivesAnalysis ? duplicate.tempo.beatsMs : isEmpty);
            expect(
                selected.tempo.musicalKey, receivesAnalysis ? 'C major' : null);
            expect(after.clipTempoStates[initial.currentCueId]?.nativeBpm,
                receivesAnalysis ? 120 : null);
          }
          expect(pathAndAnalysis, [
            ('/immutable-42', authored ? status : null),
            if (reverse) ('/immutable-42', status),
            ('/renewed-42', reverse && receivesAnalysis ? status : null),
            if (!reverse && receivesAnalysis) ('/renewed-42', status),
          ]);
          expect(after.currentCueId, initial.currentCueId);
          expect(after.currentQueueIndex, 2);
          expect(after.cues.map((cue) => cue.queueItemId), occurrenceIds);
          expect(after.localPosition.inMilliseconds, 2400);
          expect(f.playback.queue[0].extras?['url'],
              initialQueue[0].extras?['url']);
          expect(f.playback.queue[0].extras?['analysisStatus'], status);
          expect(f.playback.queue[1], same(initialQueue[1]));
          expect(after.cues.map((cue) => cue.placement),
              initial.cues.map((cue) => cue.placement));
          expect(f.playback.sessionGeneration,
              initialGeneration + (authored ? 1 : 2));
          expect(after.playing, scenario != 'newer Pause');
          expect(f.activeVoice.loads.last.path, '/renewed-42');
          expect(f.activeVoice.isPlaying, scenario != 'newer Pause');
          final newBinding =
              signedSourceBindingForItem(after.currentMediaItem!);
          expect(newBinding?.sourceRevision, f.revision);
          expect(newBinding?.authScope.isCurrent, legacy ? null : isTrue);
          if (!legacy) expect(newBinding, isNot(same(initialBinding)));
        }
        expect(
            f.voices
                .expand((voice) => voice.loads)
                .where((uri) => uri.path == '/renewed-42'),
            hasLength(retiresAuth ? 0 : 1));
        expect(f.voices.fold(0, (sum, voice) => sum + voice.plays) - playCount,
            retiresAuth || scenario == 'newer Pause' ? 0 : 1);
      } finally {
        if (!reply.isCompleted) reply.complete(f.urlReply([42]));
        if (hold != null && !hold.release.isCompleted) hold.release.complete();
        unawaited(subscription?.cancel());
        await f.close(tester);
      }
    });
  }

  for (final scenario in [
    'second Play in the gap',
    'second Play after publication',
    'newer Pause',
    'replacement',
    'selection ahead of Play',
    'selection ABA ahead of Play',
    'signed retirement',
    'signed retirement, unbound renewal',
  ]) {
    testWidgets('signed renewal settlement: $scenario', (tester) async {
      final f = await _Fixture.mount(tester)
        ..urlLifetime = const Duration(seconds: 30);
      final entered = Completer<RequestOptions>();
      final reply = Completer<ResponseBody>();
      _PauseHold? oldVoicePause;
      StreamSubscription<PlaybackSnapshot>? publication;
      try {
        await f.start(tester);
        final a = {..._tracks[0], 'duration': 24};
        final b = {..._tracks[1], 'duration': 24};
        await _whilePumping(
            tester, f.playback.playQueue([a, b, a], startIndex: 2));
        await _whilePumping(tester, f.playback.pause());
        await f.seek(tester, 2400);
        final initial = f.playback.snapshot;
        final voice = f.activeVoice;
        final issued = <String>[];
        final issuedAfterFirstSettled = <bool>[];
        var firstSettled = false;
        for (final v in f.voices) {
          v.recordPlay = (path) {
            issued.add(path);
            issuedAfterFirstSettled.add(firstSettled);
          };
        }
        final requests = <List<int>>[];
        f.respondUrls = (request) {
          final ids = (request.data['trackIds'] as List).cast<int>();
          requests.add(ids);
          if (!entered.isCompleted) {
            entered.complete(request);
            return reply.future;
          }
          return f.urlReply(ids, prefix: 'replacement');
        };

        final commandContext = tester
            .element(find.byKey(const ValueKey('soundq_desktop_command_row')));
        final playCommand =
            commandContext.read<CommandRegistry>()[CommandId.play];
        Future<void> play() =>
            playCommand.execute(CommandContext(playbackState: f.playback));
        final before = f.voices.fold(0, (sum, voice) => sum + voice.plays);
        final first = play().whenComplete(() => firstSettled = true);
        await _until(tester, () => entered.isCompleted);
        expect((await entered.future).headers['Authorization'],
            'Bearer fixture-access');
        expect(initial.currentQueueIndex, 2);
        expect(initial.currentMediaItem, same(f.playback.queue[2]));
        expect(f.playback.snapshot.playing, isFalse);
        final originalScope =
            signedSourceBindingForItem(initial.currentMediaItem!)!.authScope;
        expect(originalScope.isCurrent, isTrue);
        final hold = oldVoicePause = voice.holdNextPause();
        f.urlLifetime = const Duration(hours: 1);
        if (scenario.endsWith('unbound renewal')) f.revision = null;
        reply.complete(f.urlReply([42], prefix: 'renewed'));
        await _until(tester, () => hold.entered.isCompleted);
        // The descriptor has entered the lane, not the canonical Queue. The
        // actual outgoing voice is still held in the forced mix sync.
        expect(f.playback.queue[2], same(initial.currentMediaItem));
        expect(f.playback.snapshot.currentMediaItem,
            same(initial.currentMediaItem));
        expect(voice.loads.last.path, '/immutable-42');
        expect(issued, isEmpty);

        final selection = <Future<void>>[];
        if (scenario.startsWith('selection')) {
          selection.add(f.playback.skipToIndex(0));
          if (scenario.startsWith('selection ABA')) {
            selection.add(f.playback.skipToIndex(2));
          }
        }
        Future<void>? second;
        var prematurePublication = false;
        var publishedAfterVoiceLoad = false;
        if (scenario == 'second Play after publication') {
          publication = f.playback.snapshotStream.listen((state) {
            if (state.currentMediaItem?.extras?['url']
                        .toString()
                        .contains('/renewed-42') ==
                    true &&
                second == null) {
              publishedAfterVoiceLoad = f.voices.any((voice) =>
                  voice.isLoaded && voice.loads.last.path == '/renewed-42');
              if (publishedAfterVoiceLoad) second = play();
            }
          });
        } else {
          second = play();
          await tester.idle();
          prematurePublication = !identical(
              f.playback.snapshot.currentMediaItem, initial.currentMediaItem);
        }
        expect(issued, isEmpty, reason: 'Old voice still owns forced sync');
        // The mounted Pause command is disabled while the clock is parked.
        // Submit the real explicit Pause intent, as audio focus/OS callers can.
        final transportBefore = f.playback.transportCommandGeneration;
        final later = switch (scenario) {
          'newer Pause' => f.playback.pause(),
          'replacement' => f.playback.playQueue([b]),
          _ => null,
        };
        if (scenario == 'newer Pause') {
          expect(f.playback.transportCommandGeneration, transportBefore + 1);
        }
        if (scenario.startsWith('signed retirement')) {
          f.storage.beginAuthIntent();
          expect(originalScope.isCurrent, isFalse);
        }
        hold.release.complete();
        await _whilePumping(tester, first);
        expect(second, isNotNull);
        await _whilePumping(tester, second!);
        for (final select in selection) {
          await _whilePumping(tester, select);
        }
        if (later != null) await _whilePumping(tester, later);
        // Command barrier after both Play futures, before counting native
        // writes, so final paused state cannot hide an unwanted dispatch.
        await _whilePumping(
            tester, f.playback.setShuffleEnabled(f.playback.shuffleEnabled));
        final after = f.playback.snapshot;
        final resumed = scenario.startsWith('second Play');
        expect(
            issued,
            [
              if (resumed) '/renewed-42',
              if (scenario == 'replacement') '/replacement-43',
            ],
            reason: 'Only the newest authorized Play may dispatch');
        expect(f.voices.fold(0, (sum, voice) => sum + voice.plays) - before,
            issued.length);
        expect(requests, [
          [42],
          if (scenario == 'replacement') [43],
        ]);
        expect(after.playing, resumed || scenario == 'replacement');
        if (scenario.startsWith('signed retirement')) {
          expect(after.currentMediaItem, same(initial.currentMediaItem));
          expect(f.playback.queue[2], same(initial.currentMediaItem));
          expect(signedSourceBindingForItem(after.currentMediaItem!)?.authScope,
              same(originalScope),
              reason: 'An unbound descriptor cannot replace the retired '
                  'incumbent, even when a second Play has joined');
        }
        if (resumed) {
          expect(issuedAfterFirstSettled, [true],
              reason: 'The original Play must settle without dispatch');
        }
        if (scenario == 'second Play after publication') {
          expect(publishedAfterVoiceLoad, isTrue);
        }
        if (scenario == 'replacement') {
          expect(after.currentMediaItem?.id, '43');
        } else if (scenario == 'selection ahead of Play') {
          expect(after.currentCueId, initial.cues.first.cueId);
        } else {
          expect(after.currentCueId, initial.currentCueId);
          expect(after.currentQueueIndex, initial.currentQueueIndex);
          if (resumed) {
            expect(after.localPosition, initial.localPosition);
            expect(f.activeVoice.loads.last.path, '/renewed-42');
          }
        }
        expect(prematurePublication, isFalse,
            reason: 'A Play request cannot publish unacknowledged audio');
      } finally {
        if (!reply.isCompleted) reply.complete(f.urlReply([42]));
        if (oldVoicePause case final hold? when !hold.release.isCompleted) {
          hold.release.complete();
        }
        unawaited(publication?.cancel());
        await f.close(tester);
      }
    });
  }

  for (final scenario in [
    'Pause',
    'signed retirement',
    'incumbent scope retirement with unbound renewal',
    'late Ready after Pause with current auth',
    'current Play',
    'joining Play',
  ]) {
    testWidgets('live renewal prepare custody: $scenario', (tester) async {
      final f = await _Fixture.mount(tester)
        ..urlLifetime = const Duration(seconds: 30);
      final load = _RenewalLoadHold(buffering: scenario.startsWith('late'));
      final retiresUnbound = scenario.startsWith('incumbent scope retirement');
      final retiresScope = scenario == 'signed retirement' || retiresUnbound;
      final unbound = retiresUnbound || load.buffering;
      final issued = <(String, bool)>[];
      StreamSubscription<PlaybackSnapshot>? publication;
      try {
        await f.start(tester);
        await f.seek(tester, 2400);
        // Establish the already accepted incumbent without renewing its URL.
        await _whilePumping(tester, f.engine.play());
        final before = f.playback.snapshot;
        final queue = f.playback.queue;
        final model = f.engine.model;
        final published = <Object?>[];
        publication = f.playback.snapshotStream.listen(
            (state) => published.add(state.currentMediaItem?.extras?['url']));
        final incumbent = f.playback.capturePlayAlongSource()!;
        expect(before.playing, isTrue);
        expect(f.activeVoice.isPlaying, isTrue);
        expect(f.activeVoice.loads.last.path, '/immutable-42');
        final scope =
            signedSourceBindingForItem(before.currentMediaItem!)!.authScope;
        var firstSettled = false;
        for (final voice in f.voices) {
          voice.renewalLoad = load;
          voice.recordPlay = (path) => issued.add((path, firstSettled));
        }
        final requests = <RequestOptions>[];
        f.urlLifetime = const Duration(hours: 1);
        if (unbound) f.revision = null;
        f.respondUrls = (request) {
          final ids = (request.data['trackIds'] as List).cast<int>();
          requests.add(request);
          return f.urlReply(ids,
              prefix: requests.length == 1 ? 'renewed' : 'unexpected-retry');
        };
        final first = _routedTransport(tester, f, CommandId.play)
            .whenComplete(() => firstSettled = true);
        await _until(tester, () => load.entered.isCompleted);
        final candidate = await load.entered.future;
        expect(
            requests.single.headers['Authorization'], 'Bearer fixture-access');
        expect(f.playback.snapshot.currentMediaItem,
            same(before.currentMediaItem));
        expect(issued, isEmpty);
        expect(firstSettled, isFalse);

        final transport = f.playback.transportCommandGeneration;
        final pause = scenario == 'Pause' || load.buffering
            ? _routedTransport(tester, f, CommandId.pause)
            : null;
        if (pause != null) {
          expect(f.playback.transportCommandGeneration, transport + 1);
        }
        final joins = scenario == 'joining Play';
        final second =
            joins ? _routedTransport(tester, f, CommandId.play) : null;
        if (joins) {
          expect(f.playback.transportCommandGeneration, transport + 1);
        }
        if (retiresScope) {
          // Replace only the fixture token lifetime, even reusing the same
          // token bytes. The mounted playback account and intent do not retire.
          await f.storage.saveTokens(
              accessToken: 'fixture-access', refreshToken: 'fixture-refresh');
          expect(f.storage.captureSession().isCurrent, isTrue);
          expect(scope.isCurrent, isFalse);
          expect(f.playback.transportCommandGeneration, transport);
        }
        load.release.complete();
        await _whilePumping(tester, first);
        if (second != null) await _whilePumping(tester, second);
        if (pause != null) await _whilePumping(tester, pause);
        if (load.buffering) {
          expect(scope.isCurrent, isTrue);
          expect(candidate.isLoaded, isTrue);
          expect(candidate.isReady, isFalse);
          final seeks = candidate.seeks.length;
          candidate.emitReadiness(VoiceEventKind.ready);
          await _until(tester, () => candidate.seeks.length > seeks);
          expect(candidate.seeks.skip(seeks), [2400],
              reason: 'The late Ready continuation must actually run');
        }
        f.now = f.now.add(const Duration(milliseconds: 180));
        f.clock.tickForTest();
        await _flush(tester);
        await _whilePumping(
            tester, f.playback.setShuffleEnabled(f.playback.shuffleEnabled));

        final shouldPlay = joins || scenario == 'current Play';
        expect(issued, [if (shouldPlay) ('/renewed-42', joins)],
            reason: 'Preparation, Ready and the clock cannot inherit Play');
        expect(requests.map((request) => request.data['trackIds']), [
          [42]
        ]);
        expect(f.playback.snapshot.playing, shouldPlay);
        expect(f.playback.snapshot.currentCueId, before.currentCueId);
        expect(incumbent.isCurrent, isFalse);
        final selected = f.playback.snapshot.currentMediaItem!;
        expect(selected, same(f.playback.queue[before.currentQueueIndex!]));
        expect(Uri.parse(selected.extras!['url'] as String).path,
            retiresScope ? '/immutable-42' : '/renewed-42',
            reason: 'A retired incumbent scope must reject publication even '
                'when the candidate has no source revision');
        expect(f.playback.capturePlayAlongSource()?.sourceRevision,
            retiresScope || unbound ? null : _revision);

        if (retiresScope) {
          final cue = before.cues
              .singleWhere((cue) => cue.cueId == before.currentCueId);
          void expectIncumbentOnly() {
            final settled = f.playback.snapshot;
            expect(f.playback.queue, same(queue));
            expect(settled.currentMediaItem, same(before.currentMediaItem));
            expect(settled.sessionId, before.sessionId);
            expect(settled.currentQueueIndex, before.currentQueueIndex);
            expect(settled.currentCueId, before.currentCueId);
            expect(settled.localPosition, before.localPosition);
            expect(settled.globalPosition, before.globalPosition);
            expect(f.engine.model, same(model));
            expect(f.engine.pool.model, same(model));
            expect(f.engine.pool.activeVoices, isEmpty);
            expect(
                f.engine.pool.captureSingleSourceRead(
                    cue.cueId, cue.queueItemId, cue.trackId),
                isNull);
            expect(settled.playing, isFalse);
            expect(issued, isEmpty);
            expect(requests, hasLength(1));
            expect(published.whereType<String>(),
                everyElement(before.currentMediaItem!.extras!['url']));
            expect(f.calls, isEmpty);
          }

          expectIncumbentOnly();
          final loads = f.voices.expand((voice) => voice.loads).toList();
          await _whilePumping(
              tester, _routedTransport(tester, f, CommandId.play));
          await _flush(tester);
          expect(f.playback.transportCommandGeneration, transport + 1);
          expect(f.voices.expand((voice) => voice.loads), loads);
          expectIncumbentOnly();
        } else if (unbound) {
          expect(signedSourceBindingForItem(selected), isNull);
          expect(_toggleAction(tester), isNull);
          await _whilePumping(
              tester, _routedTransport(tester, f, CommandId.play));
          await _flush(tester);
          expect(f.playback.snapshot.playing, isTrue);
          expect(f.activeVoice, same(candidate));
          expect(issued, [('/renewed-42', true)]);
          expect(requests, hasLength(1));
          expect(f.playback.capturePlayAlongSource(), isNull);
          expect(_toggleAction(tester), isNull);
          expect(f.calls, isEmpty);
        }
      } finally {
        if (!load.release.isCompleted) load.release.complete();
        unawaited(publication?.cancel());
        await f.close(tester);
      }
    });
  }

  for (final phase in [
    'outgoing Pause',
    'entered candidate Load',
    'entered candidate Load with a newer Queue',
  ]) {
    testWidgets('failed renewal prepare custody: $phase', (tester) async {
      final f = await _Fixture.mount(tester)
        ..urlLifetime = const Duration(seconds: 30);
      final error = StateError('original fixture $phase rejection');
      final load = _RenewalLoadHold(error: error);
      _PauseHold? pause;
      StreamSubscription<PlaybackSnapshot>? subscription;
      try {
        await f.start(tester);
        final withSuccessor = phase.endsWith('newer Queue');
        if (!withSuccessor) {
          await _whilePumping(tester, f.playback.setQueueTrimStartMs(0, 700));
          await _whilePumping(tester, f.playback.setQueueTrimEndMs(0, 23000));
        }
        await f.seek(tester, 2400);
        final incumbent = f.playback.capturePlayAlongSource();
        if (withSuccessor) expect(incumbent!.isCurrent, isTrue);
        final before = f.playback.snapshot;
        final original = f.playback.queue;
        final model = f.engine.model;
        final issued = <String>[];
        for (final voice in f.voices) {
          voice.recordPlay = issued.add;
          if (phase.startsWith('entered')) voice.renewalLoad = load;
        }
        final requests = <List<int>>[];
        f.urlLifetime = const Duration(hours: 1);
        f.respondUrls = (request) {
          final ids = (request.data['trackIds'] as List).cast<int>();
          requests.add(ids);
          return f.urlReply(ids,
              prefix: switch (ids.single) {
                43 => 'successor',
                _ => requests.length == 1 ? 'renewed' : 'retry',
              });
        };
        if (phase == 'outgoing Pause') {
          pause = f.activeVoice.holdNextPause()..error = error;
        }
        expect(before.cues.first.sourceStart.inMilliseconds,
            withSuccessor ? 0 : 700);
        expect(before.cues.first.sourceEnd.inMilliseconds,
            withSuccessor ? 24000 : 23000);
        expect(before.localPosition.inMilliseconds, 2400);
        expect(before.playing, isFalse);
        final publications = <String>[];
        subscription = f.playback.snapshotStream.listen((snapshot) {
          final url = snapshot.currentMediaItem?.extras?['url'];
          if (url is String) publications.add(Uri.parse(url).path);
        });

        Object? outcome;
        final first = _routedTransport(tester, f, CommandId.play)
            .then<void>((_) {}, onError: (Object error) => outcome = error);
        await _until(tester,
            () => pause?.entered.isCompleted ?? load.entered.isCompleted);
        final attempted = phase.startsWith('entered');
        expect(load.entered.isCompleted, attempted);
        expect(f.playback.snapshot.currentMediaItem,
            same(before.currentMediaItem));
        final joined = _routedTransport(tester, f, CommandId.play);
        await tester.idle();
        final priorTransport = f.playback.transportCommandGeneration;
        final successor = withSuccessor
            ? f.playback.playQueue([
                {..._tracks[1], 'duration': 24}
              ])
            : null;
        if (successor != null) {
          await _until(
              tester,
              () =>
                  f.playback.transportCommandGeneration == priorTransport + 1);
        }
        (pause?.release ?? load.release).complete();
        await _whilePumping(tester, first);
        await _whilePumping(tester, joined);
        expect(outcome, same(error), reason: 'Do not rewrite the source error');
        if (successor != null) {
          await _whilePumping(tester, successor);
          f.now = f.now.add(const Duration(milliseconds: 180));
          f.clock.tickForTest();
          await _flush(tester);
          final accepted = f.playback.snapshot;
          expect(accepted.currentMediaItem, same(f.playback.queue.single));
          expect(accepted.currentMediaItem?.id, '43');
          expect(accepted.playing, isTrue);
          expect(f.activeVoice.loads.last.path, '/successor-43');
          expect(f.playback.capturePlayAlongSource()?.trackId, 43);
          expect(incumbent!.isCurrent, isFalse);
          expect(publications, isNot(contains('/renewed-42')));
          expect(issued, ['/successor-43']);
          expect(requests, [
            [42],
            [43]
          ]);
          return;
        }
        await _whilePumping(tester, f.playback.pause());
        f.clock.tickForTest();
        await _flush(tester);

        String? path(Object? url) => url is String ? Uri.parse(url).path : null;
        expect((
          path(f.playback.queue[before.currentQueueIndex!].extras?['url']),
          path(f.playback.snapshot.currentMediaItem?.extras?['url']),
        ), (
          '/immutable-42',
          '/immutable-42'
        ),
            reason:
                'Neither live Queue nor published snapshot accepts a failed URI');
        expect(f.playback.queue, same(original),
            reason: 'The live controller queue must never accept a failed URI');
        expect(publications, isNot(contains('/renewed-42')));
        final failed = f.playback.snapshot;
        expect(failed.currentMediaItem, same(before.currentMediaItem));
        expect(failed.currentCueId, before.currentCueId);
        expect(failed.currentQueueIndex, before.currentQueueIndex);
        expect(failed.cues.map((cue) => cue.placement),
            before.cues.map((cue) => cue.placement));
        expect(failed.localPosition, before.localPosition);
        expect(failed.playing, isFalse);
        expect(f.engine.model, same(model));
        expect(f.engine.pool.model, same(model));
        expect(failed.activeVoiceCount, 0);
        expect(f.playback.capturePlayAlongSource(), isNull);
        expect(f.voices.where((voice) => voice.isPlaying), isEmpty);
        expect(issued, isEmpty);
        expect(
            requests,
            [
              [42]
            ],
            reason: 'The joined Play must retire on rejection');

        await _whilePumping(
            tester, _routedTransport(tester, f, CommandId.play));
        expect(issued, ['/retry-42']);
        expect(requests, [
          [42],
          [42]
        ]);
        final retried = f.playback.snapshot;
        expect(retried.playing, isTrue);
        expect(retried.currentCueId, before.currentCueId);
        expect(retried.cues.map((cue) => cue.placement),
            before.cues.map((cue) => cue.placement));
        expect(retried.localPosition, before.localPosition);
        expect(f.activeVoice.loads.last.path, '/retry-42');
      } finally {
        if (pause case final hold? when !hold.release.isCompleted) {
          hold.release.complete();
        }
        if (!load.release.isCompleted) load.release.complete();
        unawaited(subscription?.cancel());
        await f.close(tester);
      }
    });
  }

  for (final scenario in [
    'fresh Play',
    'Pause before dispatch',
    'auth retirement before dispatch',
    'Pause after dispatch',
  ]) {
    testWidgets('signed bound Play at forced sync: $scenario', (tester) async {
      final f = await _Fixture.mount(tester);
      try {
        await f.start(tester);
        await f.seek(tester, 2400);
        final initial = f.playback.snapshot;
        final bound = signedSourceBindingForItem(initial.currentMediaItem!);
        expect(bound?.sourceRevision, _revision);
        expect(bound!.authScope.isCurrent, isTrue);
        final voice = f.activeVoice;
        final before = voice.plays;
        final loads = voice.loads.length;
        final seeks = voice.seeks.length;
        final seek = voice.holdNextSeek();
        final consumed = scenario == 'Pause after dispatch';
        final playHold = consumed ? voice.holdNextPlay() : null;
        try {
          final play = _routedTransport(tester, f, CommandId.play);
          await _until(tester, () => seek.entered.isCompleted);
          expect(await seek.entered.future, 2400);
          expect(f.clock.isPlaying, isFalse);
          expect(voice.plays, before);
          expect(f.playback.snapshot.currentCueId, initial.currentCueId);
          if (consumed) {
            seek.release.complete();
            await _until(tester, () => playHold!.entered.isCompleted);
            expect(voice.plays, before + 1);
          }
          // Before dispatch the visible command is disabled (clock paused),
          // but the real explicit Pause entry point can still retire intent.
          final transportBefore = f.playback.transportCommandGeneration;
          final pause =
              scenario.startsWith('Pause') ? f.playback.pause() : null;
          if (pause != null) {
            expect(f.playback.transportCommandGeneration, transportBefore + 1);
          }
          if (scenario.startsWith('auth')) {
            f.storage.beginAuthIntent();
            expect(bound.authScope.isCurrent, isFalse);
          }
          if (!seek.release.isCompleted) seek.release.complete();
          playHold?.release.complete();
          await _whilePumping(tester, play);
          if (pause != null) await _whilePumping(tester, pause);
          await _whilePumping(
              tester, f.playback.setShuffleEnabled(f.playback.shuffleEnabled));
          final shouldPlay = scenario == 'fresh Play';
          expect(voice.plays - before, shouldPlay || consumed ? 1 : 0,
              reason: 'Count actual Voice.play, not just final Pause');
          expect(voice.seeks.skip(seeks),
              [2400, if (shouldPlay || consumed) 2400]);
          expect(voice.loads, hasLength(loads));
          expect(f.playback.snapshot.currentCueId, initial.currentCueId);
          expect(f.playback.snapshot.currentMediaItem,
              same(initial.currentMediaItem));
          expect(f.playback.snapshot.playing, shouldPlay);
          expect(voice.isPlaying, shouldPlay);
        } finally {
          if (!seek.release.isCompleted) seek.release.complete();
          if (playHold != null && !playHold.release.isCompleted) {
            playHold.release.complete();
          }
        }
      } finally {
        await f.close(tester);
      }
    });
  }

  testWidgets('analysis metadata retains the admitted source, not a queued cue',
      (tester) async {
    final f = await _Fixture.mount(tester);
    await f.start(tester);
    await _whilePumping(tester, f.playback.play());
    await _open(tester);
    final source = f.playback.capturePlayAlongSource()!;
    final voice = f.activeVoice;
    final before = f.playback.sessionGeneration;
    final held = voice.holdNextPause();
    final pausing = f.playback.pause();
    try {
      await _until(tester, () => held.entered.isCompleted);
      final seekCount = f.seeks.length;
      final loads = voice.loads.length;
      final updating = f.playback.refreshTrackAnalysis(
          '42', const TrackAnalysis(status: TrackAnalysisStatus.pending));
      await tester.tap(find.bySemanticsLabel('Next: G'));
      await tester.pump();
      expect(f.playback.sessionGeneration, before);
      final drained = f.playback.setShuffleEnabled(f.playback.shuffleEnabled);
      held.release.complete();
      await _whilePumping(tester, pausing);
      await _whilePumping(tester, updating);
      await _whilePumping(tester, drained);
      await _flush(tester);
      expect(f.playback.sessionGeneration, before + 1);
      expect(f.playback.currentItem?.extras?['analysisRef'], '42');
      expect(voice.loads, hasLength(loads));
      expect(f.seeks.skip(seekCount), isEmpty,
          reason: 'The already queued cue cannot cross a session mutation');
      expect(source.isCurrent, isTrue);
      expect(source.sameLifetime(f.playback.capturePlayAlongSource()!), isTrue);
      expect(f.calls, hasLength(1), reason: 'No implicit lyric lookup');
      expect(find.text(_lines[1]), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('Next: G'));
      await _until(tester, () => f.playback.position.inMilliseconds == 5000);
      expect(f.seeks.skip(seekCount), [5000]);
    } finally {
      if (!held.release.isCompleted) held.release.complete();
      await f.close(tester);
    }
  });

  testWidgets('accepted canonical Seek retires a held routed slider preview',
      (tester) async {
    final f = await _Fixture.mount(tester);
    TestGesture? held;
    try {
      await f.start(tester);
      await f.seek(tester, 1700);
      await _open(tester);
      final before = f.playback.snapshot;
      final generation = f.playback.transportCommandGeneration;
      final seeks = f.seeks.length;
      final dragging = await _dragSlider(tester);
      held = dragging.gesture;
      expect(tester.widget<Slider>(_seek).value, dragging.target);
      expect(f.seeks, hasLength(seeks));
      expect(find.bySemanticsLabel('Now: Am'), findsOneWidget);

      await f.seek(tester, 5300);
      final live = f.playback.snapshot;
      expect(f.playback.transportCommandGeneration, greaterThan(generation));
      expect(live.sessionId, before.sessionId);
      expect(live.currentCueId, before.currentCueId);
      expect(live.currentMediaItem, same(before.currentMediaItem));
      expect(live.localPosition.inMilliseconds, 5300);
      expect(f.seeks.skip(seeks), [5300]);
      expect(tester.widget<Slider>(_seek).value, 5300,
          reason: 'The accepted Seek supersedes the held preview, before up.');
      expect(find.bySemanticsLabel('Now: G'), findsOneWidget);
      await held.moveBy(const Offset(30, 0));
      await tester.pump();
      expect(tester.widget<Slider>(_seek).value, 5300);
      await held.up();
      held = null;
      await _flush(tester);
      expect(f.seeks.skip(seeks), [5300]);

      final fresh = await _dragSlider(tester);
      held = fresh.gesture;
      await held.up();
      held = null;
      await _until(
          tester, () => f.playback.position.inMilliseconds == fresh.target);
      expect(f.seeks.skip(seeks), [5300, fresh.target]);
    } finally {
      await held?.cancel();
      await f.close(tester);
    }
  });

  for (final (scenario, decoded, ordinary, revisionPresent, maximum) in [
    ('short decoded range', 5000, 24000, true, 4999),
    ('short ordinary range', 24000, 5000, true, 4999),
    ('unknown decoded range', null, 24000, true, null),
    ('ordinary unsigned range', 24000, 24000, false, 24000),
  ]) {
    testWidgets('closed dock slider truthfully offers $scenario',
        (tester) async {
      final f = await _Fixture.mount(tester, firstTrackDurationMs: ordinary)
        ..decodedDurationMs = decoded;
      if (!revisionPresent) f.revision = null;
      TestGesture? held;
      try {
        await f.start(tester);
        expect(_panel, findsNothing);
        expect(f.playback.capturePlayAlongSource() != null, revisionPresent);
        expect(f.playback.snapshot.localDuration.inMilliseconds, ordinary);
        final slider = tester.widget<Slider>(_seek);
        final rect = tester.getRect(_seek);
        final end = Offset(rect.right - 1, rect.center.dy);
        final seeks = f.seeks.length;
        if (maximum == null) {
          expect(slider.onChanged, isNull);
          await tester.tapAt(end);
          await _flush(tester);
          expect(f.seeks, hasLength(seeks));
        } else {
          expect(slider.onChanged, isNotNull);
          expect(slider.max, maximum);
          // Read the actual rendered preview, then check the exact dispatch.
          held = await tester.startGesture(rect.center);
          await held.moveTo(
              revisionPresent ? end : rect.centerRight - const Offset(100, 0));
          await tester.pump();
          final target = tester.widget<Slider>(_seek).value.round();
          if (revisionPresent) {
            expect(target, maximum);
          } else {
            expect(target, inExclusiveRange(12000, maximum));
          }
          expect(f.seeks, hasLength(seeks));
          expect(f.playback.snapshot.localPosition, Duration.zero);
          await held.up();
          held = null;
          await _until(tester, () => f.seeks.length > seeks);
          expect(f.seeks.skip(seeks), [target]);
          expect(f.playback.snapshot.localPosition.inMilliseconds, target);
        }
        expect(f.calls, isEmpty);
      } finally {
        await held?.cancel();
        await f.close(tester);
      }
    });
  }

  testWidgets('same-cue MediaItem replacement retires a held slider preview',
      (tester) async {
    final f = await _Fixture.mount(tester)
      ..revision = null;
    TestGesture? held;
    try {
      await f.start(tester);
      await f.seek(tester, 2400);
      final before = f.playback.snapshot;
      final seeks = f.seeks.length;
      final dragging = await _dragSlider(tester);
      held = dragging.gesture;
      expect(f.playback.capturePlayAlongSource(), isNull);
      f.playback.replacePublishedMediaItem();
      await tester.idle();
      final after = f.playback.snapshot;
      expect(after.sessionId, before.sessionId);
      expect(after.currentCueId, before.currentCueId);
      expect(after.currentMediaItem?.id, before.currentMediaItem?.id);
      expect(after.currentMediaItem, isNot(same(before.currentMediaItem)));
      expect(after.localPosition, before.localPosition);
      expect(after.localDuration, before.localDuration);
      await tester.pump();
      expect(tester.widget<Slider>(_seek).value, 2400,
          reason: 'First replacement frame must show canonical time');
      await held.moveBy(const Offset(30, 0));
      await tester.pump();
      expect(tester.widget<Slider>(_seek).value, 2400,
          reason: 'More motion cannot revive the retired drag');
      f.playback.restorePublishedMediaItem();
      await held.moveBy(const Offset(30, 0));
      await tester.pump();
      expect(tester.widget<Slider>(_seek).value, 2400,
          reason: 'Restoring the original item cannot revive the old drag');
      await held.up();
      held = null;
      await _flush(tester);
      expect(f.seeks, hasLength(seeks));

      final fresh = await _dragSlider(tester);
      held = fresh.gesture;
      await held.up();
      held = null;
      await _until(tester, () => f.seeks.length > seeks);
      expect(f.seeks.skip(seeks), [fresh.target]);
    } finally {
      await held?.cancel();
      await f.close(tester);
    }
  });

  for (final releaseA in [false, true]) {
    testWidgets(
        releaseA
            ? 'legacy slider release on A cannot seek B after queued Next'
            : 'legacy selection-only control loads B at its own start',
        (tester) async {
      final f = await _Fixture.mount(tester)
        ..revision = null;
      await f.start(tester);
      await _whilePumping(tester, f.playback.play());
      final voice = f.activeVoice;
      final held = voice.holdNextPause();
      final pausing = f.playback.pause();
      try {
        await _until(tester, () => held.entered.isCompleted);
        expect(f.playback.capturePlayAlongSource(), isNull);
        final outgoing = f.playback.snapshot.currentCueId;
        final before = f.seeks.length;
        final dragging = await _dragSlider(tester);
        final generation = f.playback.transportCommandGeneration;
        await tester.tap(find.byTooltip('Next'));
        await tester.pump();
        expect(f.playback.transportCommandGeneration, greaterThan(generation),
            reason:
                'Next must have entered command admission before releasing A');
        expect(f.playback.snapshot.currentCueId, outgoing);
        expect(f.playback.snapshot.currentMediaItem?.id, '42');
        if (releaseA) {
          await dragging.gesture.up();
        } else {
          await dragging.gesture.cancel();
        }
        await tester.pump();
        expect(f.seeks.skip(before), isEmpty);
        final drained = f.playback.setShuffleEnabled(f.playback.shuffleEnabled);
        held.release.complete();
        await _whilePumping(tester, pausing);
        await _whilePumping(tester, drained);
        await _flush(tester);
        expect(f.playback.snapshot.currentMediaItem?.id, '43');
        expect(f.activeVoice.loads.last.path, '/immutable-43');
        expect(f.activeVoice.lastLoadPosition, 0);
        expect(f.seeks.skip(before), isEmpty,
            reason:
                'B loads at its selection start, never with an additional A scrub');
        expect(f.playback.snapshot.localPosition, Duration.zero);
        expect(f.calls, isEmpty);

        expect(tester.widget<Slider>(_seek).max, 24000);
        final fresh = await _dragSlider(tester);
        await fresh.gesture.up();
        await tester.pump();
        await _whilePumping(
            tester, f.playback.setShuffleEnabled(f.playback.shuffleEnabled));
        expect(f.playback.snapshot.currentMediaItem?.id, '43');
        expect(f.playback.snapshot.localPosition.inMilliseconds, fresh.target);
        expect(f.seeks.skip(before), [fresh.target]);
        final size = tester.getRect(_seek);
        await tester.tapAt(Offset(size.left + 1, size.center.dy));
        await tester.pump();
        await _whilePumping(
            tester, f.playback.setShuffleEnabled(f.playback.shuffleEnabled));
        expect(f.playback.snapshot.currentMediaItem?.id, '43');
        expect(f.playback.snapshot.localPosition, Duration.zero);
        expect(f.seeks.skip(before), [fresh.target, 0]);
        expect(f.calls, isEmpty);
      } finally {
        if (!held.release.isCompleted) held.release.complete();
        await f.close(tester);
      }
    });
  }

  testWidgets('compact line-only lyrics fit at 2x without guessing words',
      (tester) async {
    final f = await _Fixture.mount(tester);
    tester.view.physicalSize = const Size(1024, 700);
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await _flush(tester);
    await f.start(tester);
    f.respond = (request) => _json(_document(request, lineOnly: true));
    await _open(tester);
    expect(tester.getSize(_panel).width, 336);
    expect(_selectedLine(tester), _lines[0]);
    expect(_underlined(tester), isNull);
    expect(tester.getSize(_lyricsScroll).height, greaterThan(100));
    expect(tester.takeException(), isNull);
    await f.capture(tester, '05-compact-line-timed-2x');
    tester.view.physicalSize = const Size(1024, 650);
    await _flush(tester);
    expect(_toggle, findsNothing);
    expect(_panel, findsNothing);
    expect(focusIn(_seek), isTrue);
    await f.close(tester);
  });

  testWidgets('closed dock follows paused same-cue voice readiness',
      (tester) async {
    final f = await _Fixture.mount(tester);
    await f.start(tester);
    final cue = f.playback.snapshot.currentCueId!;
    final session = f.playback.sessionGeneration;
    final voice = f.activeVoice;
    final seekCount = voice.seeks.length;
    try {
      expect(_toggleAction(tester), isNotNull);
      await _publishVoice(tester, f, VoiceEventKind.buffering);
      expect(_toggleAction(tester), isNull);
      await _publishVoice(tester, f, VoiceEventKind.ready);
      expect(_toggleAction(tester), isNotNull,
          reason:
              'A closed dock must observe readiness before its first visit');
      expect(f.calls, isEmpty);
      await _open(tester);
      await _publishVoice(tester, f, VoiceEventKind.buffering);
      expect(f.playback.capturePlayAlongSource(), isNull);
      // Close the open visit while its real renderer is still buffering.
      await tester.tap(_close);
      await _paintAdmission(tester);
      expect(_panel, findsNothing);
      expect(_toggleAction(tester), isNull);
      await _publishVoice(tester, f, VoiceEventKind.ready);
      expect(f.playback.capturePlayAlongSource(), isNotNull);
      expect(_toggleAction(tester), isNotNull,
          reason: 'Closed dock must requalify on the paused voice Ready alone');
      expect(f.playback.snapshot.currentCueId, cue);
      expect(f.playback.sessionGeneration, session);
      expect(f.playback.snapshot.processingState, ProcessingState.ready);
      expect(f.playback.snapshot.playing, isFalse);
      expect(voice.seeks, hasLength(seekCount));
      expect(f.calls, hasLength(1));
      await _open(tester);
      expect(f.calls, hasLength(2));

      await tester.tap(_close);
      await _paintAdmission(tester);
      await _publishVoice(tester, f, VoiceEventKind.buffering);
      expect(_toggleAction(tester), isNull);
      await _publishVoice(tester, f, VoiceEventKind.ready);
      expect(_toggleAction(tester), isNotNull);
      expect(f.calls, hasLength(2));
    } finally {
      await f.close(tester);
    }
  });

  for (final terminal in [
    'EOF',
    'EOF then Ready',
    'EOF with two seeks',
    'error then EOF',
  ]) {
    testWidgets('held backward seek settles Play Along after $terminal',
        (tester) async {
      final f = await _Fixture.mount(tester);
      await f.start(tester);
      await f.seek(tester, 3000);
      final voice = f.activeVoice;
      final old = f.playback.capturePlayAlongSource()!;
      final cue = f.playback.snapshot.currentCueId!;
      final seekCount = voice.seeks.length;
      final hold = voice.holdNextSeek();
      _SeekHold? newer;
      StreamSubscription<void>? statusSub;
      try {
        await _open(tester);
        expect(f.calls, hasLength(1));
        await tester.tap(find.text(_lines[1]));
        await tester.idle();
        expect(hold.entered.isCompleted, isTrue);
        expect(await hold.entered.future, 1400);
        // JustAudio preserves the previously observed Ready bit at EOF.
        if (terminal == 'error then EOF') {
          await _publishVoice(tester, f, VoiceEventKind.error);
        }
        await _publishVoice(tester, f, VoiceEventKind.completed);
        expect(voice.isReady, isTrue);
        expect(old.isCurrent, isFalse);
        expect(f.playback.capturePlayAlongSource(), isNull);
        expect(find.text(_lines[1]), findsNothing);
        if (terminal == 'EOF then Ready') {
          await _publishVoice(tester, f, VoiceEventKind.ready);
          expect(f.playback.capturePlayAlongSource(), isNull);
        }
        expect(f.calls, hasLength(1));

        if (terminal == 'EOF with two seeks') {
          newer = voice.holdNextSeek();
          await f.seek(tester, 5000);
          expect(newer.entered.isCompleted, isFalse);
        }
        final settlements = <ActivePlayAlongSource?>[];
        statusSub = f.playback.playAlongVoiceChanges.listen(
            (_) => settlements.add(f.playback.capturePlayAlongSource()));
        hold.release.complete();
        await _paintAdmission(tester);
        if (newer != null) {
          expect(newer.entered.isCompleted, isTrue);
          expect(await newer.entered.future, 5000);
          expect(f.playback.capturePlayAlongSource(), isNull);
          expect(settlements, isEmpty,
              reason: 'The older EOF seek ACK does not publish settlement');
          expect(f.calls, hasLength(1));
          newer.release.complete();
          await _paintAdmission(tester);
          expect(settlements, hasLength(1));
          expect(settlements.single, isNotNull);
        }
        expect(old.isCurrent, isFalse, reason: 'EOF retires the old capture');
        expect(f.playback.snapshot.currentCueId, cue);
        expect(f.playback.snapshot.localPosition.inMilliseconds,
            newer == null ? 1400 : 5000);
        expect(f.playback.snapshot.playing, isFalse);
        expect(f.activeVoice, same(voice));
        expect(voice.loads, hasLength(1));
        expect(voice.seeks.skip(seekCount), [1400, if (newer != null) 5000]);
        final fresh = f.playback.capturePlayAlongSource();
        if (terminal == 'error then EOF') {
          expect(fresh, isNull, reason: 'EOF must not erase a real error');
          await _publishVoice(tester, f, VoiceEventKind.ready);
          expect(f.playback.capturePlayAlongSource(), isNull);
          expect(find.text(_lines[1]), findsNothing);
          expect(f.calls, hasLength(1));
        } else {
          expect(fresh, isNotNull,
              reason: 'A rewind ACK admits a fresh capture');
          expect(old.sameLifetime(fresh!), isFalse);
          await _until(tester,
              () => _selectedLine(tester) == _lines[newer == null ? 1 : 3]);
          expect(f.calls, hasLength(2));
        }
      } finally {
        if (!hold.release.isCompleted) hold.release.complete();
        if (newer != null && !newer.release.isCompleted) {
          newer.release.complete();
        }
        unawaited(statusSub?.cancel());
        await f.close(tester);
      }
    });
  }

  testWidgets('closed dock requalifies after a click lease without an output',
      (tester) async {
    final f = await _Fixture.mount(tester);
    await f.start(tester);
    final lease = f.engine.openClickAudition(ClickAuditionRequest(
      queueItemId: f.playback.capturePlayAlongSource()!.queueItemId,
      sourceBeatsMs: [],
      sourceDownbeatsMs: [],
    ));
    try {
      await _paintAdmission(tester);
      expect(f.clickOutputs, isEmpty);
      expect(f.engine.hasClickOutputCustody, isTrue);
      await _revealBlockedToggle(tester);
      await lease.dispose();
      await _paintAdmission(tester);
      expect(f.engine.hasClickOutputCustody, isFalse);
      expect(_toggleAction(tester), isNotNull);
      expect(f.calls, isEmpty);
    } finally {
      await lease.dispose();
      await f.close(tester);
    }
  });

  for (final finishOlderFirst in [false, true]) {
    testWidgets(
        'closed dock waits for all click retirements '
        '(${finishOlderFirst ? 'older drains first' : 'newer drains first'})',
        (tester) async {
      final f = await _Fixture.mount(tester);
      await f.start(tester);
      final source = f.playback.capturePlayAlongSource()!;
      final position = f.playback.snapshot.localPosition;
      ClickAuditionRequest request(int beat) => ClickAuditionRequest(
          queueItemId: source.queueItemId,
          sourceBeatsMs: [beat],
          sourceDownbeatsMs: []);
      final first = f.engine.openClickAudition(request(0));
      try {
        // The first output is still in native load when the next lease wins.
        await _paintAdmission(tester);
        final older = f.clickOutputs.single;
        expect(older.loadEntered, isTrue);
        await _revealBlockedToggle(tester);
        final second = f.engine.openClickAudition(request(1000));
        await tester.idle();
        final newer = f.clickOutputs.last;
        expect(newer, isNot(same(older)));
        expect(newer.loadEntered, isTrue);
        expect(older.stopEntered, isTrue);
        newer.finishLoad.complete();
        await second.settled;
        await second.dispose();
        await _paintAdmission(tester);
        expect(newer.stopEntered, isTrue);
        expect(f.engine.hasClickOutputCustody, isTrue);
        expect(_toggleAction(tester), isNull);

        final drains = finishOlderFirst ? [older, newer] : [newer, older];
        for (final output in drains) {
          output.finishStop.complete();
          await _paintAdmission(tester);
          expect(output.disposeEntered, isTrue);
          expect(f.engine.hasClickOutputCustody, isTrue);
          expect(_toggleAction(tester), isNull);
          output.finishDispose.complete();
          await _paintAdmission(tester);
          final last = identical(output, drains.last);
          expect(f.engine.hasClickOutputCustody, !last);
          expect(_toggleAction(tester), last ? isNotNull : isNull,
              reason: 'Only the final native dispose releases click custody');
        }
        expect(f.playback.snapshot.localPosition, position);
        expect(f.playback.snapshot.playing, isFalse);
        expect(f.calls, isEmpty);
        older.finishLoad.complete();
        await first.settled;
        expect(older.postLoadMutations, 0);
        await _open(tester);
        expect(f.calls, hasLength(1));
      } finally {
        for (final output in f.clickOutputs) {
          output.releaseAll();
        }
        await f.close(tester);
      }
    });
  }

  testWidgets('unmounted dock ignores pending click and voice publications',
      (tester) async {
    final f = await _Fixture.mount(tester);
    await f.start(tester);
    final lease = f.engine.openClickAudition(ClickAuditionRequest(
      queueItemId: f.playback.capturePlayAlongSource()!.queueItemId,
      sourceBeatsMs: [0],
      sourceDownbeatsMs: [],
    ));
    await tester.idle();
    final output = f.clickOutputs.single;
    try {
      expect(output.loadEntered, isTrue);
      final opening = lease.settled;
      await lease.dispose();
      output.finishStop.complete();
      await tester.idle();
      expect(output.disposeEntered, isTrue);
      final voice = f.activeVoice;
      await tester.pumpWidget(const SizedBox());
      expect(f.engine.hasClickOutputCustody, isTrue);
      voice.emitReadiness(VoiceEventKind.buffering);
      voice.emitReadiness(VoiceEventKind.ready);
      output.finishDispose.complete();
      output.finishLoad.complete();
      await opening;
      await tester.idle();
      expect(f.engine.hasClickOutputCustody, isFalse);
      expect(output.postLoadMutations, 0);
      expect(tester.takeException(), isNull);
      expect(f.calls, isEmpty);
    } finally {
      output.releaseAll();
      await f.close(tester);
    }
  });

  testWidgets('legacy source plays but cannot open or request Play Along',
      (tester) async {
    final f = await _Fixture.mount(tester)
      ..revision = null;
    await f.start(tester);
    expect(f.playback.snapshot.currentMediaItem?.title, _tracks[0]['title']);
    expect(f.playback.capturePlayAlongSource(), isNull);
    expect(
        tester
            .widget<IconButton>(find.byWidgetPredicate(
              (w) => w is IconButton && w.tooltip == 'Play Along',
            ))
            .onPressed,
        isNull);
    await tester.tap(_toggle, warnIfMissed: false);
    await _flush(tester);
    expect(_panel, findsNothing);
    expect(f.calls, isEmpty);
    await f.close(tester);
  });
  testWidgets(
      'Queue follow-up: signed EOF survives crossfade preference reload',
      (tester) async {
    final f = await _Fixture.mount(tester)
      ..urlLifetime = const Duration(seconds: 30);
    final load = _RenewalLoadHold();
    StreamSubscription<PlaybackSnapshot>? subscription;
    try {
      await f.start(tester);
      await _whilePumping(
          tester,
          f.playback.playQueue([
            {..._tracks[0], 'duration': 24}
          ]));
      final selected = f.playback.snapshot;
      expect(selected.playing, isTrue);
      f.now = f.now.add(selected.globalDuration - selected.globalPosition);
      f.clock.tickForTest();
      await _until(
          tester,
          () =>
              f.playback.snapshot.processingState ==
                  ProcessingState.completed &&
              f.engine.activeVoiceCount == 0);
      final completed = f.playback.snapshot;
      final incumbent =
          signedSourceBindingForItem(completed.currentMediaItem!)!;
      final before = f.engine.model;
      await _whilePumping(
          tester,
          f.playback.applyAudioDefaults(
              const AudioPlaybackDefaults(defaultCrossfadeMs: 3000)));
      final adopted = f.engine.model;
      expect(adopted, isNot(same(before)));
      expect(f.engine.pool.model, same(adopted));
      expect(adopted.clips.single.placement, before.clips.single.placement);
      expect(adopted.clips.single.rateAutomation,
          before.clips.single.rateAutomation);
      expect(f.playback.snapshot.globalPosition, completed.globalPosition);
      expect(f.playback.snapshot.processingState, ProcessingState.completed);
      expect(f.playback.snapshot.playing, isFalse);
      expect(f.playback.capturePlayAlongSource(), isNull);
      expect(signedSourceBindingForItem(f.playback.snapshot.currentMediaItem!),
          same(incumbent));

      final urls = <String>[];
      subscription = f.playback.snapshotStream.listen((snapshot) {
        final binding = signedSourceBindingForItem(snapshot.currentMediaItem!);
        if (binding != null) urls.add(binding.uri.path);
      });
      final requests = <RequestOptions>[];
      f.urlLifetime = const Duration(hours: 1);
      f.respondUrls = (request) {
        requests.add(request);
        return f.urlReply([42], prefix: 'renewed');
      };
      int plays() => f.voices.fold(0, (count, voice) => count + voice.plays);
      final priorPlays = plays();
      for (final voice in f.voices) {
        voice.renewalLoad = load;
      }
      var settled = false;
      final play = _routedTransport(tester, f, CommandId.play)
          .then<Object?>((_) => null, onError: (Object e) => e)
          .whenComplete(() => settled = true);
      await _until(tester, () => load.entered.isCompleted || settled);
      expect(load.entry?.position, 0,
          reason:
              'fresh Play must load at the earned replay start: ${settled ? await play : 'pending'}');
      expect(load.entry?.source.path, '/renewed-42');
      expect(settled, isFalse);
      expect(urls, isNot(contains('/renewed-42')));
      expect(plays(), priorPlays);
      load.release.complete();
      await _until(tester, () => settled);
      expect(await play, isNull);
      expect(urls, contains('/renewed-42'));
      expect(f.playback.snapshot.currentCueId, selected.currentCueId);
      expect(f.playback.snapshot.localPosition, Duration.zero);
      expect(f.playback.snapshot.playing, isTrue);
      expect(plays(), priorPlays + 1);
      expect(requests, hasLength(1));
      expect(requests.single.headers['Authorization'], 'Bearer fixture-access');
      expect((requests.single.data['trackIds'] as List).cast<int>(), [42]);
    } finally {
      unawaited(subscription?.cancel());
      if (!load.release.isCompleted) load.release.complete();
      await f.close(tester);
    }
  });

  for (final superseded in [false, true]) {
    testWidgets('completed Queue renewal replay: newer Pause=$superseded',
        (tester) async {
      final f = await _Fixture.mount(tester)
        ..urlLifetime = const Duration(seconds: 30);
      final entered = Completer<RequestOptions>();
      final reply = Completer<ResponseBody>();
      final load = _RenewalLoadHold();
      try {
        await f.start(tester);
        final a = {..._tracks[0], 'duration': 24};
        final b = {..._tracks[1], 'duration': 24};
        await _whilePumping(
            tester, f.playback.playQueue([a, b, a], startIndex: 2));
        await _flush(tester);
        final selected = f.playback.snapshot;
        expect(selected.currentQueueIndex, 2);
        expect(selected.playing, isTrue);
        expect(selected.localDuration.inMilliseconds, 24000);
        f.now = f.now.add(selected.globalDuration - selected.globalPosition);
        f.clock.tickForTest();
        await _until(
            tester,
            () =>
                f.playback.snapshot.processingState ==
                    ProcessingState.completed &&
                f.engine.activeVoiceCount == 0);
        final completed = f.playback.snapshot;
        expect(completed.currentCueId, selected.currentCueId);
        expect(completed.localPosition, completed.localDuration);
        expect(completed.playing, isFalse);
        expect(f.engine.activeVoiceCount, 0);
        final firstOccurrence = f.playback.queue.first;
        final plays = f.voices.fold(0, (count, voice) => count + voice.plays);
        for (final voice in f.voices) {
          voice.renewalLoad = load;
        }
        final requests = <List<int>>[];
        f.respondUrls = (request) {
          requests.add((request.data['trackIds'] as List).cast<int>());
          if (!entered.isCompleted) entered.complete(request);
          return reply.future;
        };
        final commandContext = tester
            .element(find.byKey(const ValueKey('soundq_desktop_command_row')));
        final playCommand =
            commandContext.read<CommandRegistry>()[CommandId.play];
        Future<void> play() =>
            playCommand.execute(CommandContext(playbackState: f.playback));
        var firstSettled = false;
        final first = play().whenComplete(() => firstSettled = true);
        await _until(tester, () => entered.isCompleted);
        expect((await entered.future).headers['Authorization'],
            'Bearer fixture-access');
        expect(f.playback.snapshot.currentMediaItem,
            same(completed.currentMediaItem));
        f.urlLifetime = const Duration(hours: 1);
        reply.complete(f.urlReply([42], prefix: 'renewed'));
        await _until(tester, () => load.entered.isCompleted || firstSettled);
        expect(load.entered.isCompleted, isTrue,
            reason:
                'renewal at EOF must load the selected cue at replay start, not publish an empty endpoint at ${f.engine.positionMs} ms');
        expect(f.playback.snapshot.currentMediaItem,
            same(completed.currentMediaItem));
        expect(f.voices.fold(0, (count, voice) => count + voice.plays), plays);
        final joined = play();
        final pause = superseded ? f.playback.pause() : null;
        load.release.complete();
        await _whilePumping(tester, first);
        await _whilePumping(tester, joined);
        if (pause != null) await _whilePumping(tester, pause);
        await _flush(tester);
        expect(f.playback.snapshot.currentCueId, completed.currentCueId);
        expect(f.playback.snapshot.currentQueueIndex, 2);
        expect(f.playback.queue.first, same(firstOccurrence));
        expect(f.playback.snapshot.localPosition, Duration.zero);
        expect(f.activeVoice.loads.last.path, '/renewed-42');
        expect(f.activeVoice.lastLoadPosition, 0);
        expect(f.playback.snapshot.playing, !superseded);
        expect(f.voices.fold(0, (count, voice) => count + voice.plays),
            plays + (superseded ? 0 : 1));
        if (superseded) {
          await _whilePumping(tester, play());
          expect(f.activeVoice.isPlaying, isTrue);
          expect(f.voices.fold(0, (count, voice) => count + voice.plays),
              plays + 1);
        }
        expect(requests, [
          [42]
        ]);
      } finally {
        if (!reply.isCompleted) reply.complete(f.urlReply([42]));
        if (!load.release.isCompleted) load.release.complete();
        await f.close(tester);
      }
    });
  }

  for (final scenario in [
    'natural EOF',
    'decoder rejection',
    'manual endpoint before renewal',
    'active seek to endpoint before renewal',
    'manual endpoint',
    'active cue',
    'analysis metadata',
    'analysis metadata on a non-straight Queue',
    'analysis then trim',
  ]) {
    testWidgets('selected renewal failure retry: $scenario', (tester) async {
      final f = await _Fixture.mount(tester)
        ..urlLifetime = const Duration(seconds: 30);
      final decoderError = scenario == 'decoder rejection'
          ? StateError('fixture decoder rejected selected renewal')
          : null;
      final late = _RenewalLoadHold(error: decoderError);
      final retry = _RenewalLoadHold(path: '/retry-42');
      final unload = _PauseHold();
      final requests = <List<int>>[];
      final publishedUrls = <String>[];
      StreamSubscription<PlaybackSnapshot>? subscription;
      Future<void> play() => _routedTransport(tester, f, CommandId.play);
      int plays() => f.voices.fold(0, (count, voice) => count + voice.plays);
      final insideCue = scenario == 'active cue';
      final loadPosition = insideCue ? 2400 : 0;
      final refreshesAnalysis = scenario.startsWith('analysis');
      final nonStraight =
          scenario == 'analysis metadata on a non-straight Queue';
      final activeEndpoint =
          scenario == 'active seek to endpoint before renewal';
      final manualBefore =
          activeEndpoint || scenario == 'manual endpoint before renewal';
      final selectedIndex = refreshesAnalysis ? 0 : 1;
      Future<void> updateAnalysis(String key, int day) =>
          f.playback.refreshTrackAnalysis(
              '42',
              TrackAnalysis(
                status: TrackAnalysisStatus.analyzed,
                updatedAt: DateTime.utc(2035, 2, day),
                summary: TrackAnalysisSummary(
                  bpm: const AnalysisValue(value: 120, confidence: 0.99),
                  key: AnalysisValue(value: key),
                ),
              ));
      try {
        await f.start(tester);
        final a = {..._tracks[0], 'duration': 24};
        await _whilePumping(
            tester,
            f.playback.playQueue(refreshesAnalysis ? [a] : [a, a],
                startIndex: selectedIndex));
        if (refreshesAnalysis) {
          await _whilePumping(tester, updateAnalysis('C major', 2));
        }
        if (nonStraight) {
          await _whilePumping(
              tester,
              f.playback
                  .setQueueTimelineStartMs(0, 3000, snapToDownbeat: false));
          await f.seek(tester, 0);
          expect(f.playback.snapshot.cues.single.timelineStart,
              const Duration(seconds: 3));
        }
        final incumbentSource = f.playback.capturePlayAlongSource();
        expect(incumbentSource?.isCurrent, nonStraight ? isNull : isTrue);
        final selected = f.playback.snapshot;
        expect(selected.playing, isTrue);
        if (insideCue) {
          await f.seek(tester, loadPosition);
          expect(f.playback.snapshot.playing, isTrue);
        } else {
          if (activeEndpoint) {
            final unadvancedTime = f.now;
            await f.seek(tester, selected.localDuration.inMilliseconds);
            expect(f.now, unadvancedTime);
            expect(f.engine.positionMs, f.engine.durationMs);
          }
          f.now = f.now.add(selected.globalDuration - selected.globalPosition);
          f.clock.tickForTest();
          await _until(
              tester,
              () =>
                  f.playback.snapshot.processingState ==
                      ProcessingState.completed &&
                  f.engine.activeVoiceCount == 0);
        }
        if (manualBefore && !activeEndpoint) {
          await f.seek(tester, selected.localDuration.inMilliseconds);
        }
        final before = f.playback.snapshot;
        final incumbentModel = f.engine.model;
        expect(before.currentCueId, selected.currentCueId);
        expect(
            before.localPosition,
            insideCue
                ? Duration(milliseconds: loadPosition)
                : before.localDuration);
        final beforePlays = plays();
        final generation = f.playback.sessionGeneration;
        final incumbentBinding =
            signedSourceBindingForItem(before.currentMediaItem!)!;
        for (final voice in f.voices) {
          voice.renewalLoad = late;
        }
        f.urlLifetime = const Duration(hours: 1);
        f.respondUrls = (request) {
          final ids = (request.data['trackIds'] as List).cast<int>();
          requests.add(ids);
          return f.urlReply(ids,
              prefix: requests.length == 1 ? 'renewed' : 'retry');
        };
        subscription = f.playback.snapshotStream.listen((snapshot) {
          final binding =
              signedSourceBindingForItem(snapshot.currentMediaItem!);
          if (binding != null) publishedUrls.add(binding.uri.path);
        });

        var firstSettled = false;
        final first = play()
            .then<Object?>((_) => null, onError: (Object e) => e)
            .whenComplete(() => firstSettled = true);
        await _until(tester, () => late.entered.isCompleted || firstSettled);
        if (manualBefore) {
          expect(late.entered.isCompleted, isFalse,
              reason: 'positioning at the endpoint must not authorize replay');
          expect(
              await first,
              isA<StateError>().having((error) => error.message, 'message',
                  'Renewed source did not acknowledge load'));
          expect(f.playback.snapshot.currentMediaItem,
              same(before.currentMediaItem));
          expect(f.playback.snapshot.globalPosition, before.globalPosition);
          expect(f.engine.pool.model, same(incumbentModel));
          expect(plays(), beforePlays);
          expect(publishedUrls, isNot(contains('/renewed-42')));
          return;
        }
        expect(late.entered.isCompleted, isTrue,
            reason: 'first Play must enter selected Load');
        expect(late.entry, (
          source:
              Uri.parse('https://objects.example/renewed-42?signature=fixture'),
          position: loadPosition
        ));
        final detached = await late.entered.future;
        if (decoderError != null) {
          // Bind unload to the exact voice whose selected Load entered. The
          // synthetic rejection happens before FakeVoice marks it loaded.
          detached.renewalUnload = unload;
          expect(unload.entered.isCompleted, isFalse);
          late.release.complete();
          await _until(tester, () => unload.entered.isCompleted);
          await _flush(tester);
          expect(firstSettled, isTrue,
              reason: 'Decoder error must return while its unload is held');
          expect(await first, same(decoderError));
          expect(unload.unloaded.isCompleted, isFalse);
          expect(detached.isLoaded, isFalse);
        } else {
          detached.renewalUnload = unload;
          await tester.pump(const Duration(seconds: 14));
          expect(firstSettled, isFalse);
          await tester.pump(const Duration(seconds: 1));
          await _until(tester, () => firstSettled);
          expect(
              await first,
              isA<TimeoutException>().having((error) => error.duration,
                  'deadline', const Duration(seconds: 15)));
        }
        expect(unload.entered.isCompleted, decoderError != null);
        expect(f.playback.sessionGeneration, generation + 1);
        expect(f.engine.model, same(incumbentModel));
        expect(f.engine.pool.model, same(incumbentModel));

        void expectParked([
          PlaybackSnapshot? reference,
          ProcessingState expectedState = ProcessingState.idle,
        ]) {
          final parked = reference ?? before;
          final snapshot = f.playback.snapshot;
          expect(snapshot.currentMediaItem, same(parked.currentMediaItem));
          expect(snapshot.currentCueId, parked.currentCueId);
          expect(snapshot.globalPosition, parked.globalPosition);
          expect(snapshot.processingState, expectedState);
          expect(snapshot.playing, isFalse);
          expect(f.engine.activeVoiceCount, 0);
          expect(f.playback.capturePlayAlongSource(), isNull);
          expect(incumbentSource?.isCurrent, nonStraight ? isNull : isFalse);
          expect(publishedUrls, isNot(contains('/renewed-42')));
          expect(publishedUrls, isNot(contains('/retry-42')));
          expect(plays(), beforePlays);
        }

        expectParked();
        if (decoderError == null) {
          late.release.complete();
          await _until(tester, () => unload.entered.isCompleted);
          // The exact timed-out Load returned and emitted Ready before unload.
          expect(detached.isReady, isTrue);
          expect(detached.loads.last, late.entry!.source);
          expectParked();
          unload.release.complete();
          await _until(tester, () => !detached.isLoaded);
          expectParked();
        } else {
          unload.release.complete();
          await _until(tester, () => unload.unloaded.isCompleted);
          expectParked();
        }

        if (refreshesAnalysis) {
          final oldCue = before.cues.single;
          expect(oldCue.tempo.nativeBpm, 120);
          expect(f.engine.model.isStraightListeningQueue, !nonStraight);
          final oldMapping = f.engine.model.clips.single.rateAutomation;
          final loads = f.voices.expand((voice) => voice.loads).length;
          await _whilePumping(tester, updateAnalysis('G major', 3));
          await _flush(tester);
          final refreshed = f.playback.snapshot;
          final newCue = refreshed.cues.single;
          expect(f.playback.sessionGeneration, generation + 2);
          expect(
              refreshed.currentMediaItem, isNot(same(before.currentMediaItem)));
          expect(refreshed.currentMediaItem?.extras?['analysisUpdatedAt'],
              DateTime.utc(2035, 2, 3).toIso8601String());
          expect(newCue, isNot(same(oldCue)));
          expect(newCue.tempo.nativeBpm, oldCue.tempo.nativeBpm);
          expect(newCue.queueItemId, oldCue.queueItemId);
          expect(newCue.cueId, oldCue.cueId);
          expect(newCue.placement, oldCue.placement);
          expect(signedSourceBindingForItem(newCue.mediaItem),
              same(incumbentBinding));
          expect(refreshed.globalPosition, before.globalPosition);
          expect(refreshed.globalDuration, before.globalDuration);
          expect(f.engine.model.isStraightListeningQueue, !nonStraight);
          expect(f.engine.model.clips.single.rateAutomation, oldMapping);
          expect(f.engine.model, same(f.engine.pool.model));
          expect(f.voices.expand((voice) => voice.loads), hasLength(loads));
          expect(requests, [
            [42]
          ]);
          expectParked(refreshed,
              nonStraight ? ProcessingState.ready : ProcessingState.idle);
          if (scenario == 'analysis then trim') {
            await _whilePumping(tester, f.playback.setQueueTrimEndMs(0, 23000));
            final trimmed = f.playback.snapshot;
            expect(trimmed.currentCueId, newCue.cueId);
            expect(trimmed.cues.single.sourceEnd.inMilliseconds, 23000);
            expect(trimmed.cues.single.placement, isNot(newCue.placement));
            expect(trimmed.globalPosition, trimmed.globalDuration);
            expect(trimmed.playing, isFalse);
            expect(f.engine.activeVoiceCount, 0);
          }
        }
        if (scenario == 'manual endpoint') {
          await f.seek(tester, before.localDuration.inMilliseconds);
        }
        final retryFrom = f.playback.snapshot;
        for (final voice in f.voices) {
          voice.renewalLoad = retry;
        }
        var secondSettled = false;
        final second = play()
            .then<Object?>((_) => null, onError: (Object e) => e)
            .whenComplete(() => secondSettled = true);
        await _until(tester, () => retry.entered.isCompleted || secondSettled);
        expect(requests, [
          [42],
          [42]
        ]);
        if (scenario == 'manual endpoint' || scenario == 'analysis then trim') {
          expect(retry.entered.isCompleted, isFalse);
          expect(
              await second,
              isA<StateError>().having((error) => error.message, 'message',
                  'Renewed source did not acknowledge load'));
          expectParked(retryFrom);
        } else {
          expect(retry.entry?.position, loadPosition,
              reason:
                  'fresh Play must reach selected Load at $loadPosition ms; '
                  'outcome: ${secondSettled ? await second : 'pending'}');
          expect(retry.entry?.source.path, '/retry-42');
          await tester.pump();
          expect(secondSettled, isFalse);
          expect(f.playback.snapshot.currentMediaItem,
              same(retryFrom.currentMediaItem));
          expect(publishedUrls, isNot(contains('/retry-42')));
          expect(plays(), beforePlays);
          retry.release.complete();
          await _until(tester, () => secondSettled);
          expect(await second, isNull);
          final replayed = f.playback.snapshot;
          final binding =
              signedSourceBindingForItem(replayed.currentMediaItem!)!;
          expect(binding, isNot(same(incumbentBinding)));
          expect(binding.uri, retry.entry!.source);
          expect(f.playback.capturePlayAlongSource()?.isCurrent,
              nonStraight ? isNull : isTrue);
          expect(incumbentSource?.isCurrent, nonStraight ? isNull : isFalse);
          expect(publishedUrls, contains('/retry-42'));
          expect(replayed.currentCueId, before.currentCueId);
          expect(replayed.currentQueueIndex, selectedIndex);
          expect(replayed.localPosition, Duration(milliseconds: loadPosition));
          expect(replayed.playing, isTrue);
          expect(f.activeVoice.loads.last, binding.uri);
          expect(plays(), beforePlays + 1);
        }
      } finally {
        unawaited(subscription?.cancel());
        for (final barrier in [late.release, retry.release, unload.release]) {
          if (!barrier.isCompleted) barrier.complete();
        }
        await f.close(tester);
      }
    });
  }
}

Future<void> _flush(WidgetTester tester) async {
  // Dio uses an isolate-backed transformer for the guarded streaming reply.
  // Drain its real event turn as well as Flutter's virtual frame queue.
  for (var i = 0; i < 3; i++) {
    await tester.pump(const Duration(milliseconds: 1));
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 8)));
  }
  await tester.pumpAndSettle();
}

VoidCallback? _toggleAction(WidgetTester tester) => tester
    .widget<IconButton>(find.byWidgetPredicate(
      (w) => w is IconButton && w.tooltip == 'Play Along',
    ))
    .onPressed;

Future<void> _paintAdmission(WidgetTester tester) async {
  // Paint the deferred admission frame without advancing the fixture clock.
  await tester.pump();
  await tester.pump();
  await tester.pump();
}

Future<void> _revealBlockedToggle(WidgetTester tester) async {
  // Seed denied admission through an actual host reveal even on #603, so the
  // regression fails at recovery, not at the preceding custody/readiness loss.
  tester.view.physicalSize = const Size(960, 600);
  await _paintAdmission(tester);
  expect(_toggle, findsNothing);
  tester.view.physicalSize = const Size(1440, 900);
  await _paintAdmission(tester);
  expect(_toggleAction(tester), isNull);
}

Future<void> _publishVoice(
    WidgetTester tester, _Fixture f, VoiceEventKind kind) async {
  final cue = f.playback.snapshot.currentCueId!;
  const idleTurns = 60;
  var observed = false;
  final subscription = f.engine.pool.voiceStatusStream.listen((status) {
    if (status[cue] == kind) observed = true;
  });
  try {
    f.activeVoice.emitReadiness(kind);
    for (var turn = 0; turn < idleTurns; turn++) {
      await tester.idle();
      if (observed) break;
    }
    expect(observed, isTrue,
        reason:
            'Missing ${kind.name} voice status for $cue after $idleTurns idle turns');
  } finally {
    // This broadcast controller removes the listener synchronously; it has no
    // async onCancel work. Keep subsequent pumps on the fixture's fake clock.
    unawaited(subscription.cancel());
  }
  await _paintAdmission(tester);
}

Future<void> _routedTransport(
        WidgetTester tester, _Fixture fixture, CommandId command) =>
    tester
        .element(find.byKey(const ValueKey('soundq_desktop_command_row')))
        .read<CommandRegistry>()[command]
        .execute(CommandContext(playbackState: fixture.playback));

Future<void> _until(WidgetTester tester, bool Function() ready) async {
  for (var turn = 0; turn < 60 && !ready(); turn++) {
    await tester.pump(const Duration(milliseconds: 1));
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
  }
  expect(ready(), isTrue);
  await _flush(tester);
}

Future<void> _open(WidgetTester tester, {bool held = false}) async {
  await tester.tap(_toggle);
  await _flush(tester);
  expect(_panel, findsOneWidget);
  if (!held) {
    await _until(
        tester, () => find.text('Finding timed lyrics…').evaluate().isEmpty);
  }
}

TextButton _button(WidgetTester tester, String label) =>
    tester.widget<TextButton>(find.widgetWithText(TextButton, label));

String? _selectedLine(WidgetTester tester) {
  final selected = find.descendant(
      of: _lyricsScroll,
      matching: find.byWidgetPredicate((widget) =>
          widget is Semantics && widget.properties.selected == true));
  return selected.evaluate().isEmpty
      ? null
      : tester.widget<Semantics>(selected).properties.label?.split(',').first;
}

String? _underlined(WidgetTester tester) {
  Iterable<TextSpan> spans(InlineSpan span) sync* {
    if (span is! TextSpan) return;
    yield span;
    for (final child in span.children ?? const <InlineSpan>[]) {
      yield* spans(child);
    }
  }

  final texts =
      find.descendant(of: _lyricsScroll, matching: find.byType(RichText));
  final active = texts
      .evaluate()
      .map((e) => e.widget as RichText)
      .expand((w) => spans(w.text))
      .where((part) => part.style?.decoration == TextDecoration.underline);
  return active.isEmpty ? null : active.single.text;
}

bool focusIn(Finder finder) {
  final context = FocusManager.instance.primaryFocus?.context;
  final candidates = finder.evaluate().toSet();
  if (candidates.contains(context)) return true;
  var inside = false;
  context?.visitAncestorElements((element) {
    inside = candidates.contains(element);
    return !inside;
  });
  return inside;
}

// Inject the exact publication edge: ordinary queue replacements also change
// the session ID, which would hide a cue-only preview identity bug.
class _RoutedPlayback extends PlaybackState {
  _RoutedPlayback(super.engine, {required super.signedAudioUrlService});

  PlaybackSnapshot? _publication;

  @override
  PlaybackSnapshot get snapshot => _publication ?? super.snapshot;

  void replacePublishedMediaItem() {
    final selected = super.snapshot;
    _publication = PlaybackSnapshot(
      sessionId: selected.sessionId,
      cues: selected.cues,
      currentCueId: selected.currentCueId,
      currentQueueIndex: selected.currentQueueIndex,
      currentMediaItem: selected.currentMediaItem!.copyWith(),
      localPosition: selected.localPosition,
      localDuration: selected.localDuration,
      globalPosition: selected.globalPosition,
      globalDuration: selected.globalDuration,
      playing: selected.playing,
      processingState: selected.processingState,
      activeVoiceCount: selected.activeVoiceCount,
      continuationDisposition: selected.continuationDisposition,
      playbackSpeed: selected.playbackSpeed,
      pitchPreservationFallback: selected.pitchPreservationFallback,
      pitchFallbackClipIds: selected.pitchFallbackClipIds,
      clipTempoStates: selected.clipTempoStates,
    );
    notifyListeners();
  }

  void restorePublishedMediaItem() {
    _publication = null;
    notifyListeners();
  }
}

class _AnalysisObservingApi extends ApiClient {
  _AnalysisObservingApi({required super.storage, required super.dio});

  Completer<void>? observeNextAnalysis;

  @override
  Future<TrackAnalysis> getTrackAnalysis(int trackId) async {
    final observed = trackId == 42 ? observeNextAnalysis : null;
    if (observed != null) observeNextAnalysis = null;
    try {
      return await super.getTrackAnalysis(trackId);
    } finally {
      observed?.complete();
    }
  }
}

class _Fixture {
  _Fixture() {
    storage = SecureStorage(tokenStorage: MemoryTokens());
    wire = Wire((request) {
      if (request.path == '/playback/urls') {
        final ids = (request.data['trackIds'] as List).cast<int>();
        return respondUrls?.call(request) ?? urlReply(ids);
      }
      if (request.path == '/mix-plans') return _json({'mixes': [], 'total': 0});
      if (request.path == '/queue') return _json({'tracks': []});
      if (request.path.contains('/analysis') && respondAnalysis != null) {
        return respondAnalysis!(request);
      }
      if (!request.path.contains('/play-along')) {
        throw StateError('Unexpected API request ${request.path}');
      }
      calls.add(request);
      return respond?.call(request) ?? _json(_document(request));
    });
    dio = Dio()..httpClientAdapter = wire;
    api = _AnalysisObservingApi(storage: storage, dio: dio);
    engine = PlaybackEngine.withClock(
        clock: clock,
        clickAudioOutputFactory: () {
          final output = _HeldClickOutput();
          clickOutputs.add(output);
          return output;
        },
        voiceFactory: () {
          final v = _RoutedVoice('fixture-${voices.length}')
            ..reportedDurationMs = decodedDurationMs;
          voices.add(v);
          return v;
        });
    playback = _RoutedPlayback(engine,
        signedAudioUrlService: SignedAudioUrlService(api));
  }

  DateTime now = DateTime.utc(2036);
  late final clock = DefaultTimelineClock(now: () => now);
  late final SecureStorage storage;
  late final _AnalysisObservingApi api;
  late final Wire wire;
  late final Dio dio;
  late final _RoutedPlayback playback;
  late final PlaybackEngine engine;
  final voices = <_RoutedVoice>[];
  final clickOutputs = <_HeldClickOutput>[];
  _RoutedVoice get activeVoice => voices.singleWhere((v) => v.isLoaded);
  List<int> get seeks => voices.expand((v) => v.seeks).toList();
  late final GoRouter router;
  bool _closed = false;
  final calls = <RequestOptions>[];
  String? revision = _revision;
  int? decodedDurationMs = 24000;
  Duration urlLifetime = const Duration(hours: 1);
  FutureOr<ResponseBody>? Function(RequestOptions)? respondUrls;
  FutureOr<ResponseBody> Function(RequestOptions)? respond;
  FutureOr<ResponseBody> Function(RequestOptions)? respondAnalysis;

  ResponseBody urlReply(List<int> ids, {String prefix = 'immutable'}) => _json({
        'urls': [
          for (final id in ids)
            {
              'trackId': id,
              'url': 'https://objects.example/$prefix-$id?signature=fixture',
              'expiresAt':
                  DateTime.now().toUtc().add(urlLifetime).toIso8601String(),
              if (revision != null) 'sourceRevision': revision,
            }
        ]
      });

  static Future<_Fixture> mount(WidgetTester tester,
      {int firstTrackDurationMs = 24000,
      bool withQueueProvider = false}) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1440, 900);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    if (_output.isNotEmpty) await tester.runAsync(loadFlightFonts);
    // testWidgets enables semantics by default.
    final f = _Fixture();
    final auth = _Auth();
    final router = f.router = createRouter(auth)..go('/library');
    final commands = CommandRegistry(playbackState: f.playback);
    final liked = LikedTracksState(LibraryService(f.api));
    addTearDown(() async {
      router.dispose();
      auth.dispose();
      commands.dispose();
      liked.dispose();
      if (!f._closed) {
        f.playback.dispose();
        await f.clock.dispose();
      }
    });
    final prefs = await SharedPreferences.getInstance();
    final downloads = _Downloads();
    addTearDown(downloads.dispose);
    await tester.pumpWidget(ProviderScope(
      overrides: [sharedPreferencesProvider.overrideWithValue(prefs)],
      child: MultiProvider(
        providers: [
          Provider<ApiClient>.value(value: f.api),
          if (withQueueProvider)
            ChangeNotifierProvider<QueueProvider>(
                create: (_) => QueueProvider(f.api)),
          ChangeNotifierProvider<PlaybackState>.value(value: f.playback),
          Provider<CommandRegistry>.value(value: commands),
          Provider<OfflineDatabase>.value(
              value: _Library(firstTrackDurationMs)),
          InheritedProvider<ConnectivityService>.value(value: _Offline()),
          ChangeNotifierProvider<DownloadState>.value(value: downloads),
          ChangeNotifierProvider<LikedTracksState>.value(value: liked),
        ],
        child: RepaintBoundary(
            key: _root,
            child: MaterialApp.router(
              routerConfig: router,
              debugShowCheckedModeBanner: false,
              builder: (context, child) => CommandHost(
                registry: commands,
                contextFor: (_) => CommandContext(playbackState: f.playback),
                child: child!,
              ),
            )),
      ),
    ));
    await _flush(tester);
    expect(find.text('Northbound Lights'), findsOneWidget);
    return f;
  }

  Future<void> start(WidgetTester tester) async {
    await storage.saveTokens(
        accessToken: 'fixture-access', refreshToken: 'fixture-refresh');
    await tester.tap(find.text('Northbound Lights'));
    for (var turn = 0; turn < 60 && !playback.snapshot.playing; turn++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(playback.snapshot.playing, isTrue);
    await _whilePumping(tester, playback.pause());
    await _flush(tester);
    if (revision != null) {
      expect(playback.capturePlayAlongSource()?.trackId, 42);
    }
  }

  Future<void> seek(WidgetTester tester, int ms) async {
    await _whilePumping(tester, playback.seek(Duration(milliseconds: ms)));
    await _flush(tester);
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    _closed = true;
    playback.dispose();
    await _whilePumping(tester, clock.dispose());
    await _flush(tester);
  }

  Future<void> capture(WidgetTester tester, String name) async {
    if (_output.isEmpty) return;
    final boundary =
        tester.renderObject<RenderRepaintBoundary>(find.byKey(_root));
    await tester.runAsync(() async {
      final image = await boundary.toImage(pixelRatio: 1);
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      final output = File('$_output/$name.png');
      await output.parent.create(recursive: true);
      await output.writeAsBytes(bytes!.buffer.asUint8List());
      image.dispose();
    });
  }
}

Map<String, Object?> _document(
  RequestOptions request, {
  String chordStatus = 'ready',
  String lyricStatus = 'ready',
  String? lyricRevision,
  String lyricTag = '',
  bool lineOnly = false,
  int lyricStartMs = 0,
}) {
  final resolve = request.queryParameters.isNotEmpty;
  final lines = <Map<String, Object>>[];
  for (var i = 0; i < _lines.length; i++) {
    final start = lyricStartMs + i * 1400;
    final text = lyricTag + _lines[i];
    final split = text.indexOf(' ') + 1;
    lines.add({
      'start_ms': start,
      'end_ms': start + 1300,
      'text': text,
      if (!lineOnly)
        'words': [
          {
            'start_ms': start,
            'end_ms': start + 450,
            'text': text.substring(0, split)
          },
          {
            'start_ms': start + 450,
            'end_ms': start + 1250,
            'text': text.substring(split)
          },
        ],
    });
  }
  return {
    'track_id': int.parse(request.path.split('/')[2]),
    'source_revision': _revision,
    'lyric_revision': lyricRevision ?? _lyricRevision,
    'duration_ms': 24000,
    'lyrics': {
      'status': resolve ? lyricStatus : 'not_requested',
      if (resolve && lyricStatus == 'ready')
        'cues': {
          'provider': 'amll',
          'provider_id': '7',
          'match': 'isrc',
          'timing': lineOnly ? 'line' : 'word',
          'lines': lines,
        },
    },
    'chords': {
      'status': chordStatus,
      if (chordStatus == 'ready')
        'chart': {
          'analyzer': 'chordino',
          'analyzer_version': '1.0',
          'duration_ms': 24000,
          'segments': [
            for (final (start, end, symbol) in const [
              (0, 3000, 'C'),
              (3000, 4000, 'N'),
              (5000, 10500, 'G'),
              (11000, 16900, 'Am'),
              (17500, 24000, 'F'),
            ])
              {'start_ms': start, 'end_ms': end, 'symbol': symbol},
          ],
        },
    },
  };
}

Future<void> _awaitAnalysisRequest(
    WidgetTester tester, bool Function() ready) async {
  // The desktop Save button animates while PATCH is held. Do not use
  // pumpAndSettle until the request releases and its response is consumed.
  for (var turn = 0; turn < 60 && !ready(); turn++) {
    await tester.pump(const Duration(milliseconds: 1));
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
  }
  expect(ready(), isTrue,
      reason: 'analysis request reached the authenticated transport');
}

// These are the unmodified bytes written by Go's AnalysisResponse serializer.
ResponseBody _originWire(String name) => ResponseBody.fromString(
      File('test/fixtures/queue_analysis_request_custody/$name.json')
          .readAsStringSync(),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType]
      },
    );

String? _originBinding(_Fixture f, int index) =>
    signedSourceBindingForItem(f.playback.queue[index])?.sourceRevision;

double? _originBpm(_Fixture f, int index) =>
    f.playback.timelineModel.clips[index].tempo.nativeBpm;

ResponseBody _json(Object value, [int status = 200, String? retry]) =>
    ResponseBody.fromString(jsonEncode(value), status, headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
      'cache-control': ['private, no-store'],
      if (retry != null) 'retry-after': [retry],
    });

DioException _lostChordReply(RequestOptions request) =>
    DioException.connectionError(
        requestOptions: request, reason: 'fixture lost reply after dispatch');

class _HeldClickOutput implements ClickAudioOutput {
  final finishLoad = Completer<void>();
  final finishStop = Completer<void>();
  final finishDispose = Completer<void>();
  bool loadEntered = false;
  bool stopEntered = false;
  bool disposeEntered = false;
  int postLoadMutations = 0;

  @override
  bool isLoaded = false;
  @override
  bool isPlaying = false;
  @override
  int? positionMs;

  @override
  Future<void> load(ProjectedClickTrack track,
      {required int initialPositionMs}) async {
    loadEntered = true;
    await finishLoad.future;
    isLoaded = true;
    positionMs = initialPositionMs;
  }

  @override
  Future<void> seek(int positionMs) async {
    postLoadMutations++;
    this.positionMs = positionMs;
  }

  @override
  Future<void> setVolume(double linearGain) async => postLoadMutations++;

  @override
  Future<void> play() async {
    postLoadMutations++;
    isPlaying = true;
  }

  @override
  Future<void> pause() async {
    postLoadMutations++;
    isPlaying = false;
  }

  @override
  void setAsyncFailureHandler(ClickAudioOutputFailureHandler? handler) {}

  @override
  Future<void> stop() async {
    stopEntered = true;
    await finishStop.future;
    isPlaying = false;
  }

  @override
  Future<void> dispose() async {
    disposeEntered = true;
    await finishDispose.future;
    isLoaded = false;
  }

  void releaseAll() {
    for (final gate in [finishLoad, finishStop, finishDispose]) {
      if (!gate.isCompleted) gate.complete();
    }
  }
}

class _PauseHold {
  Object? error;
  final entered = Completer<void>();
  final release = Completer<void>();
  final unloaded = Completer<void>();
}

class _RenewalLoadHold {
  _RenewalLoadHold(
      {this.path = '/renewed-42', this.buffering = false, this.error});
  final String path;
  final bool buffering;
  final Object? error;
  ({Uri source, int position})? entry;
  final entered = Completer<_RoutedVoice>();
  final release = Completer<void>();
}

class _SeekHold {
  final entered = Completer<int>();
  final release = Completer<void>();
}

class _RoutedVoice extends FakeVoice {
  _RoutedVoice(super.debugId);
  _PauseHold? _hold;
  _SeekHold? _seekHold;
  _PauseHold? _playHold;
  _RenewalLoadHold? renewalLoad;
  _PauseHold? renewalUnload;
  int plays = 0;
  void Function(String)? recordPlay;

  @override
  Future<void> play() async {
    plays++;
    recordPlay?.call(loads.last.path);
    final hold = _playHold;
    _playHold = null;
    await super.play();
    if (hold != null) {
      hold.entered.complete();
      await hold.release.future;
    }
  }

  _PauseHold holdNextPlay() => _playHold = _PauseHold();

  _PauseHold holdNextPause() => _hold = _PauseHold();
  _SeekHold holdNextSeek() => _seekHold = _SeekHold();

  @override
  Future<void> seekLocal(int localPositionMs) async {
    final hold = _seekHold;
    _seekHold = null;
    await super.seekLocal(localPositionMs);
    if (hold != null) {
      hold.entered.complete(localPositionMs);
      await hold.release.future;
    }
  }

  @override
  Future<void> pause() async {
    final hold = _hold;
    if (hold != null) {
      if (!hold.entered.isCompleted) hold.entered.complete();
      await hold.release.future;
      if (identical(_hold, hold)) _hold = null;
      if (hold.error case final error?) throw error;
    }
    await super.pause();
  }

  final _sourceEvents = StreamController<VoiceEvent>.broadcast();
  bool _buffering = false;
  int? lastLoadPosition;
  @override
  Stream<VoiceEvent> get events => _sourceEvents.stream;
  @override
  bool get isReady => super.isReady && !_buffering;

  @override
  Future<void> load(Uri source, {int initialLocalPositionMs = 0}) async {
    final hold = source.path == renewalLoad?.path ? renewalLoad : null;
    if (hold != null) {
      hold.entry = (source: source, position: initialLocalPositionMs);
      hold.entered.complete(this);
      await hold.release.future;
      if (hold.error case final error?) throw error;
    }
    _buffering = hold?.buffering ?? false;
    lastLoadPosition = initialLocalPositionMs;
    await super.load(source, initialLocalPositionMs: initialLocalPositionMs);
    _sourceEvents.add(VoiceEvent(
        _buffering ? VoiceEventKind.buffering : VoiceEventKind.ready));
  }

  @override
  Future<void> release() async {
    final hold = renewalUnload;
    if (hold != null) {
      renewalUnload = null;
      hold.entered.complete();
      await hold.release.future;
    }
    await super.release();
    hold?.unloaded.complete();
  }

  void emitReadiness(VoiceEventKind kind) {
    _buffering = kind == VoiceEventKind.buffering;
    _sourceEvents.add(VoiceEvent(kind));
  }

  @override
  Future<void> dispose() async {
    await _sourceEvents.close();
    await super.dispose();
  }
}

class _Auth extends ChangeNotifier implements AuthState {
  @override
  bool get isBiometricLocked => false;
  @override
  bool get hasLocalSession => true;
  @override
  bool get isAuthenticated => true;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Library extends Fake implements OfflineDatabase {
  _Library(this.firstTrackDurationMs);

  final int firstTrackDurationMs;

  @override
  Future<({List<Track> tracks, int total})> getLibraryTracksWithCount({
    bool downloadedOnly = false,
    VerificationFilter verificationFilter = VerificationFilter.all,
    int limit = 20,
    int offset = 0,
  }) async =>
      (
        tracks: [
          Track.fromJson(
              {..._tracks.first, 'duration_ms': firstTrackDurationMs}),
          ..._tracks.skip(1).map(Track.fromJson),
        ],
        total: _tracks.length,
      );

  @override
  Future<Map<VerificationFilter, int>> getLibraryTrackCounts() async =>
      {VerificationFilter.all: _tracks.length};
}

Future<({TestGesture gesture, int target})> _dragSlider(
    WidgetTester tester) async {
  final origin = tester.getCenter(_seek);
  final width = tester.getSize(_seek).width;
  final gesture = await tester.startGesture(origin);
  await gesture.moveBy(Offset(width * .05, 0));
  await tester.pump();
  final target = tester.widget<Slider>(_seek).value.round();
  expect(target, greaterThan(10000),
      reason: 'The actual slider must preview an admitted drag');
  return (gesture: gesture, target: target);
}

Future<void> _emitReadiness(WidgetTester tester, _Fixture f, _RoutedVoice voice,
    String selection, VoiceEventKind kind) async {
  final observed =
      f.engine.pool.voiceStatusStream.firstWhere((s) => s[selection] == kind);
  voice.emitReadiness(kind);
  await _whilePumping(tester, observed.then<void>((_) {}));
  // Positive observation: this is the actual pool status, not a test-set snapshot.
  expect(voice.isReady, kind == VoiceEventKind.ready);
  await _flush(tester);
}

Future<void> _whilePumping(WidgetTester tester, Future<void> operation) async {
  var done = false;
  final future = operation.whenComplete(() => done = true);
  for (var turn = 0; !done && turn < 60; turn++) {
    await tester.pump(const Duration(milliseconds: 20));
  }
  expect(done, isTrue, reason: 'Canonical playback command must settle');
  await future;
}

class _Downloads extends ChangeNotifier implements DownloadState {
  @override
  DownloadProgress? getProgress(int id) => null;
  @override
  Future<bool> isDownloaded(int id) async => false;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Offline extends Fake implements ConnectivityService {
  @override
  bool get isOnline => false;
}
