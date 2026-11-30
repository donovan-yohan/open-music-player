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
import 'package:open_music_player/core/audio/playback_state.dart';
import 'package:open_music_player/core/audio/signed_audio_url_service.dart';
import 'package:open_music_player/core/auth/auth_state.dart';
import 'package:open_music_player/core/commands/command_registry.dart';
import 'package:open_music_player/core/commands/app_command.dart';
import 'package:open_music_player/core/commands/command_widgets.dart';
import 'package:open_music_player/core/download/download_state.dart';
import 'package:open_music_player/core/engine/playback_engine.dart';
import 'package:open_music_player/core/engine/timeline_clock.dart';
import 'package:open_music_player/core/engine/voice.dart';
import 'package:open_music_player/core/network/connectivity_service.dart';
import 'package:open_music_player/core/providers/settings_provider.dart';
import 'package:open_music_player/core/services/library_service.dart';
import 'package:open_music_player/core/services/liked_tracks_state.dart';
import 'package:open_music_player/core/storage/offline_database.dart';
import 'package:open_music_player/core/storage/secure_storage.dart';
import 'package:open_music_player/features/dj/dj_screen.dart';
import 'package:open_music_player/shared/models/models.dart';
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
      final ordered = f.engine.pool.voiceStatusStream
          .map((status) => status[selection])
          .where((status) => status != null)
          .take(2)
          .toList();
      voice.emitReadiness(VoiceEventKind.buffering);
      voice.emitReadiness(VoiceEventKind.ready);
      await tester.idle();
      expect(await ordered, [VoiceEventKind.buffering, VoiceEventKind.ready]);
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
    final entered = Completer<void>();
    f.dio.interceptors
        .add(InterceptorsWrapper(onRequest: (options, handler) async {
      if (options.method == 'POST' &&
          options.path.endsWith('/play-along/chords')) {
        entered.complete();
        await gate.future;
      }
      handler.next(options);
    }));
    await tester.tap(find.text('Generate chords'));
    await _until(tester, () => entered.isCompleted);
    expect(f.calls.map((call) => call.method), ['GET']);
    final source = f.playback.capturePlayAlongSource()!;

    f.router.go('/dj');
    await tester
        .idle(); // Let GoRouter accept the route; do not draw DJ/allocate voices.
    expect(f.router.routerDelegate.currentConfiguration.uri.path, '/dj');
    expect(find.byType(DjScreen), findsNothing);
    expect(source.isCurrent, isTrue,
        reason: 'Only the UI route guard changed.');
    gate.complete();
    // Return before any frame can mount the independent hardware-capable route.
    f.router.go('/library');
    await _flush(tester);
    expect(find.byType(DjScreen), findsNothing);
    expect(_panel, findsNothing);
    expect(f.calls.map((call) => call.method), ['GET']);
    await f.close(tester);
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

class _Fixture {
  _Fixture() {
    storage = SecureStorage(tokenStorage: MemoryTokens());
    wire = Wire((request) {
      if (request.path == '/playback/urls') {
        final ids = (request.data['trackIds'] as List).cast<int>();
        return _json({
          'urls': [
            for (final id in ids)
              {
                'trackId': id,
                'url':
                    'https://objects.example/immutable-$id?signature=fixture',
                'expiresAt': DateTime.now()
                    .toUtc()
                    .add(const Duration(hours: 1))
                    .toIso8601String(),
                if (revision != null) 'sourceRevision': revision,
              }
          ]
        });
      }
      if (request.path == '/mix-plans') return _json({'mixes': [], 'total': 0});
      if (!request.path.contains('/play-along')) {
        throw StateError('Unexpected API request ${request.path}');
      }
      calls.add(request);
      return respond?.call(request) ?? _json(_document(request));
    });
    dio = Dio()..httpClientAdapter = wire;
    api = ApiClient(storage: storage, dio: dio);
    engine = PlaybackEngine.withClock(
        clock: clock,
        voiceFactory: () {
          final v = _RoutedVoice('fixture-${voices.length}')
            ..reportedDurationMs = 24000;
          voices.add(v);
          return v;
        });
    playback = PlaybackState(engine,
        signedAudioUrlService: SignedAudioUrlService(api));
  }

  DateTime now = DateTime.utc(2036);
  late final clock = DefaultTimelineClock(now: () => now);
  late final SecureStorage storage;
  late final ApiClient api;
  late final Wire wire;
  late final Dio dio;
  late final PlaybackState playback;
  late final PlaybackEngine engine;
  final voices = <_RoutedVoice>[];
  _RoutedVoice get activeVoice => voices.singleWhere((v) => v.isLoaded);
  List<int> get seeks => voices.expand((v) => v.seeks).toList();
  late final GoRouter router;
  bool _closed = false;
  final calls = <RequestOptions>[];
  String? revision = _revision;
  FutureOr<ResponseBody> Function(RequestOptions)? respond;

  static Future<_Fixture> mount(WidgetTester tester) async {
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
          ChangeNotifierProvider<PlaybackState>.value(value: f.playback),
          Provider<CommandRegistry>.value(value: commands),
          Provider<OfflineDatabase>.value(value: _Library()),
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
}) {
  final resolve = request.queryParameters.isNotEmpty;
  final lines = <Map<String, Object>>[];
  for (var i = 0; i < _lines.length; i++) {
    final start = i * 1400;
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

ResponseBody _json(Object value, [int status = 200, String? retry]) =>
    ResponseBody.fromString(jsonEncode(value), status, headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
      'cache-control': ['private, no-store'],
      if (retry != null) 'retry-after': [retry],
    });

class _PauseHold {
  final entered = Completer<void>();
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
    _buffering = false;
    lastLoadPosition = initialLocalPositionMs;
    await super.load(source, initialLocalPositionMs: initialLocalPositionMs);
    _sourceEvents.add(const VoiceEvent(VoiceEventKind.ready));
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
  @override
  Future<({List<Track> tracks, int total})> getLibraryTracksWithCount({
    bool downloadedOnly = false,
    VerificationFilter verificationFilter = VerificationFilter.all,
    int limit = 20,
    int offset = 0,
  }) async =>
      (tracks: _tracks.map(Track.fromJson).toList(), total: _tracks.length);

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
