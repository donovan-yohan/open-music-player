import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:go_router/go_router.dart';
import 'package:just_audio/just_audio.dart' show ProcessingState;
import 'package:provider/provider.dart';

import '../../core/api/api_client.dart';
import '../../core/audio/playback_media_item_source.dart';
import '../../core/audio/playback_state.dart';
import '../../core/audio/playback_session.dart';
import '../../core/audio/player_presentation.dart';
import '../../core/commands/command_registry.dart';
import '../../core/engine/macos_signed_queue_transport.dart'
    show macosSignedQueueEnabled;
import '../../core/play_along/play_along_client.dart';
import 'desktop_listening_shell.dart';
import 'desktop_play_along_panel.dart';
import 'desktop_play_along_visit.dart';
import 'desktop_queue_dj_visit.dart';
import 'desktop_transport.dart';

/// Owns a visit, never a playback session. Route transitions (including the
/// root DJ routes with their own output) revoke before old widgets unmount.
class DesktopPlayAlongHost extends StatefulWidget {
  const DesktopPlayAlongHost({
    super.key,
    required this.routerDelegate,
    required this.compact,
    required this.selectedIndex,
    required this.onDestinationSelected,
    required this.child,
    this.queueDjExit,
  });

  final GoRouterDelegate routerDelegate;
  final bool compact;
  final int selectedIndex;
  final ValueChanged<int> onDestinationSelected;
  final Widget child;
  final DesktopQueueDjExit? queueDjExit;

  @override
  State<DesktopPlayAlongHost> createState() => _DesktopPlayAlongHostState();
}

class _DesktopPlayAlongHostState extends State<DesktopPlayAlongHost> {
  final _toggleFocus = FocusNode(debugLabel: 'Play Along toggle');
  final _closeFocus = FocusNode(debugLabel: 'Close Play Along');
  final _dockFocus =
      FocusNode(debugLabel: 'Play Along dock', skipTraversal: true);
  final _seekFocus = FocusNode(debugLabel: 'Listening seek');
  final _primaryFocus = FocusNode(debugLabel: 'Listening primary transport');
  final _scrub = DesktopTransportScrub();
  late final _chordCooldown =
      DesktopChordCooldown((scope) => _api?.acceptsAuthSession(scope) ?? false);

  PlaybackState? _playback;
  ApiClient? _api;
  ActivePlayAlongSource? _admitted;
  int? _admittedReadiness;
  ActivePlayAlongSource? _lastVisited;
  RetainedPlayAlong? _retained;
  DesktopPlayAlongVisit? _visit;
  StreamSubscription<PlaybackSnapshot>? _snapshots;
  StreamSubscription<void>? _voiceChanges;
  bool _open = false;
  bool _waiting = false;
  bool _fits = false;
  bool _frameQueued = false;
  int _epoch = 0;
  late RouteMatchList _route;
  DesktopQueueDjVisit? _dj;
  CommandRegistry? _registry;
  VoidCallback? _unbindTransportGuard;
  late final FutureOr<bool> Function() _confirmDjExit = _confirmExit;
  bool _keepDjDesktop() => _dj?.keepDesktop ?? false;

  bool Function() _captureDjAuthScope() {
    final api = _api;
    final scope = api?.captureAuthSession();
    return () =>
        identical(_api, api) &&
        (scope == null || api!.acceptsAuthSession(scope));
  }

  FutureOr<bool> _confirmExit() {
    final dj = _dj;
    if (dj == null || !dj.shown) return true;
    return dj.requestLeave(context);
  }

  void _linkExit(DesktopQueueDjExit? owner) {
    owner?.confirm = _confirmDjExit;
    owner?.keepDesktop = _keepDjDesktop;
  }

  void _unlinkExit(DesktopQueueDjExit? owner) {
    if (owner != null && identical(owner.confirm, _confirmDjExit)) {
      owner.confirm = null;
      owner.keepDesktop = null;
    }
  }

  Future<void> _selectDestination(int index) async {
    if (_dj?.shown == true) {
      if (index == 4) return; // Queue already owns this route.
      if (!await _confirmExit() || !mounted) return;
    }
    widget.onDestinationSelected(index);
  }

  @override
  void initState() {
    super.initState();
    _route = widget.routerDelegate.currentConfiguration;
    widget.routerDelegate.addListener(_routeChanged);
    _linkExit(widget.queueDjExit);
  }

  void _bind(PlaybackState? playback, ApiClient? api) {
    if (identical(playback, _playback) && identical(api, _api)) return;
    if (!identical(api, _api)) _dj?.stemApiWillChange();
    _detach();
    _retire();
    _endVisit();
    _lastVisited = null;
    _retained = null;
    _setAdmission(null);
    _playback = playback;
    _api = api;
    _dj?.syncFLX4Authority();
    playback?.addListener(_playbackChanged);
    api?.authSessionChanges.addListener(_playbackChanged);
    if (_fits) {
      _setAdmission(_capture());
      _waiting = _songPending;
    }
  }

  @override
  void didUpdateWidget(covariant DesktopPlayAlongHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.queueDjExit != widget.queueDjExit) {
      _unlinkExit(oldWidget.queueDjExit);
      _dj?.dispose();
      _dj = null;
      _linkExit(widget.queueDjExit);
    }
    if (oldWidget.routerDelegate != widget.routerDelegate) {
      oldWidget.routerDelegate.removeListener(_routeChanged);
      widget.routerDelegate.addListener(_routeChanged);
      _routeChanged();
    }
  }

  void _detach() {
    _playback?.removeListener(_playbackChanged);
    _api?.authSessionChanges.removeListener(_playbackChanged);
    unawaited(_voiceChanges?.cancel());
    _voiceChanges = null;
  }

  void _endVisit() {
    _open = false;
    unawaited(_snapshots?.cancel());
    _snapshots = null;
  }

  void _retire() {
    _epoch++;
    final old = _visit;
    _visit = null; // Guard before removing listeners, timers or presentation.
    old?.dispose();
  }

  void _routeChanged() {
    final route = widget.routerDelegate.currentConfiguration;
    if (_route == route) return;
    _route = route;
    _dj?.retire();
    _retire();
    _lastVisited = null;
    _retained = null;
    _endVisit();
    _scrub.cancel();
    _refreshFrame();
  }

  ActivePlayAlongSource? _capture() {
    final api = _api;
    final playback = _playback;
    if (api == null || playback == null) return null;
    if (_voiceChanges == null) {
      final item = playback.snapshot.currentMediaItem;
      if (item != null && signedSourceBindingForItem(item) != null) {
        // A published source can qualify later on a voice-only edge. Observe
        // before checking readiness, and keep one observer across dock visits.
        _voiceChanges = playback.playAlongVoiceChanges.listen((_) {
          if (mounted &&
              identical(_playback, playback) &&
              identical(_api, api)) {
            _playbackChanged();
          }
        });
      }
    }
    if (_songPending) return null;
    final admitted = _admitted;
    final source = admitted != null && admitted.isCurrent
        ? admitted
        : playback.capturePlayAlongSource();
    return source != null && api.acceptsAuthSession(source.authScope)
        ? source
        : null;
  }

  bool get _songPending {
    final playback = _playback;
    if (playback == null || playback.isResolvingSignedUrl) return true;
    final snapshot = playback.snapshot;
    return snapshot.currentMediaItem == null ||
        snapshot.processingState == ProcessingState.loading ||
        snapshot.processingState == ProcessingState.buffering ||
        PlayerPresentation.fromSnapshot(snapshot) == PlayerPresentation.waiting;
  }

  void _playbackChanged() {
    _dj?.syncFLX4Authority();
    if (!_fits) return;
    final old = _admitted;
    final now = _capture();
    final waiting = _songPending;
    final sameSource = now != null && old?.sameLifetime(now) == true;
    final changed = old == null
        ? now != null
        : !sameSource || now.readinessEpoch != _admittedReadiness;
    if (!changed && (!_open || _waiting == waiting)) return;
    _setAdmission(now);
    _waiting = waiting;
    if (_open && changed) {
      final outgoing = _visit;
      if (outgoing != null && (now == null || sameSource)) {
        _retained = outgoing.retained;
      }
      _retire();
      if (now != null) _admitVisit(now);
    }
    _refreshFrame();
  }

  void _refreshFrame() {
    if (!mounted || _frameQueued) return;
    _frameQueued = true;
    // Playback/source changes can be emitted by a descendant during layout.
    // Retire authority synchronously; defer presentation mutation only.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _frameQueued = false;
      if (mounted) setState(() {});
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _setAdmission(ActivePlayAlongSource? source) {
    _admitted = source;
    _admittedReadiness = source?.readinessEpoch;
  }

  void _admitVisit(ActivePlayAlongSource source) {
    final epoch = _epoch;
    final readiness = source.readinessEpoch;
    final route = _route;
    final sameSource = _lastVisited?.sameLifetime(source) == true;
    final visit = DesktopPlayAlongVisit(
        source,
        PlayAlongClient(_api!),
        () =>
            mounted &&
            _open &&
            _fits &&
            _epoch == epoch &&
            source.readinessEpoch == readiness &&
            widget.routerDelegate.currentConfiguration == route,
        _chordCooldown,
        retained: sameSource ? _retained : null);
    _visit = visit;
    _lastVisited = source;
    _retained = null;
    // If eligibility merely dipped (e.g. the same voice buffered), do not
    // convert that observation into another external lyrics request.
    if (!sameSource) unawaited(visit.resolveLyrics());
  }

  void _toggle() {
    if (_open) {
      _close();
      return;
    }
    final source = _capture();
    if (!_fits || source == null || _songPending) return;
    final playback = _playback!;
    setState(() {
      _setAdmission(source);
      _waiting = false;
      _open = true;
      // PlaybackState's general notifier repeats position/chrome changes but
      // can coalesce ready snapshots with the same selected item/position.
      _snapshots = playback.snapshotStream.listen((_) {
        if (mounted && _open && identical(_playback, playback)) {
          _playbackChanged();
        }
      });
      _admitVisit(source);
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _open && _fits) _closeFocus.requestFocus();
    });
  }

  void _close() {
    if (!_open) return;
    _scrub.cancel();
    setState(() {
      _endVisit();
      _retire();
      _lastVisited = null;
      _retained = null;
    });
    if (_admitted?.isCurrent ?? false) {
      _toggleFocus.requestFocus();
    } else {
      // The now-disabled toggle cannot take focus during a source transition.
      _focusTransportAfterLayout();
    }
  }

  void _focusTransportAfterLayout() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_seekFocus.context != null && _seekFocus.canRequestFocus) {
        _seekFocus.requestFocus();
      } else if (_primaryFocus.context != null &&
          _primaryFocus.canRequestFocus) {
        _primaryFocus.requestFocus();
      }
    });
  }

  KeyEventResult _keyEvent(FocusNode _, KeyEvent event) {
    if (event is! KeyDownEvent ||
        event.logicalKey != LogicalKeyboardKey.escape) {
      return KeyEventResult.ignored;
    }
    if (_dj?.shown == true) {
      final editor = FocusManager.instance.primaryFocus?.context;
      if (editor?.widget is EditableText ||
          editor?.findAncestorWidgetOfExactType<EditableText>() != null) {
        FocusManager.instance.primaryFocus?.unfocus();
      } else if (!_dj!.busy) {
        unawaited(_confirmExitAsFuture());
      }
      return KeyEventResult.handled;
    }
    if (_scrub.isPreviewing) {
      _scrub.cancel();
      return KeyEventResult.handled;
    }
    if (_open && (_dockFocus.hasFocus || _toggleFocus.hasFocus)) {
      _close();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  Future<void> _confirmExitAsFuture() async {
    await _confirmExit();
  }

  ({Widget transport, Widget? playAlong}) _chrome(double? dockWidth) {
    final dj = _dj;
    final fits = dockWidth != null && dj?.shown != true;
    if (fits != _fits) {
      _fits = fits;
      if (fits) {
        _setAdmission(_capture());
        _waiting = _songPending;
      } else {
        if (_dockFocus.hasFocus || _toggleFocus.hasFocus) {
          _focusTransportAfterLayout();
        }
        _endVisit();
        _retire();
        _lastVisited = null;
        _retained = null;
        _setAdmission(null);
      }
    }
    final visit = _visit;
    final ownsSource = visit?.isCurrent ?? false;
    final item = ownsSource ? _playback!.snapshot.currentMediaItem : null;
    return (
      transport: DesktopTransport(
        dj: dj?.ownsDock == true ? dj : null,
        blockOrdinaryInput: dj?.blocksOrdinaryTransport == true,
        seekFocus: _seekFocus,
        primaryFocus: _primaryFocus,
        scrub: _scrub,
        captureScrubSource: fits ? _capture : null,
        playAlongToggle: !fits || _api == null
            ? null
            : DesktopPlayAlongToggle(
                focusNode: _toggleFocus,
                selected: _open,
                onPressed:
                    _open || (_admitted != null && !_waiting) ? _toggle : null,
              ),
      ),
      playAlong: !_open || !fits
          ? null
          : Focus(
              focusNode: _dockFocus,
              child: DesktopPlayAlongPanel(
                compact: dockWidth == 336,
                closeFocus: _closeFocus,
                onClose: _close,
                waiting: _waiting,
                title: item?.title,
                artist: item?.artist,
                artwork: item?.artUri,
                visit: ownsSource ? visit : null,
                playback: _playback!,
                scrub: _scrub,
              ),
            ),
    );
  }

  @override
  void dispose() {
    _unlinkExit(widget.queueDjExit);
    _unbindTransportGuard?.call();
    _dj?.dispose();
    _detach();
    widget.routerDelegate.removeListener(_routeChanged);
    _endVisit();
    _retire();
    _scrub.dispose();
    _chordCooldown.dispose();
    _toggleFocus.dispose();
    _closeFocus.dispose();
    _dockFocus.dispose();
    _seekFocus.dispose();
    _primaryFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    _bind(context.select<PlaybackState?, PlaybackState?>((owner) => owner),
        context.watch<ApiClient?>());
    final playback = _playback;
    if (_dj != null &&
        (!identical(_dj!.playback, playback) || widget.queueDjExit == null)) {
      _dj!.dispose();
      _dj = null;
    }
    if (_dj == null &&
        widget.queueDjExit != null &&
        macosSignedQueueEnabled &&
        playback?.signedQueueTransportAvailable == true) {
      final exit = widget.queueDjExit!;
      _dj = DesktopQueueDjVisit(
          playback!,
          () =>
              mounted &&
              identical(widget.queueDjExit, exit) &&
              widget.routerDelegate.currentConfiguration.uri.path == '/queue',
          exit.auth,
          _captureDjAuthScope,
          stemApi: () => _api);
    }
    final registry =
        macosSignedQueueEnabled ? context.read<CommandRegistry?>() : null;
    if (!identical(registry, _registry)) {
      _unbindTransportGuard?.call();
      _registry = registry;
      _unbindTransportGuard = registry?.registerOrdinaryTransportGuard(
          () => _dj?.blocksOrdinaryTransport != true);
    }
    Widget shell(Widget child) => Focus(
          onKeyEvent: _keyEvent,
          canRequestFocus: false,
          child: DesktopListeningShell(
            compact: widget.compact || _dj?.compactRail == true,
            selectedIndex: widget.selectedIndex,
            onDestinationSelected: _selectDestination,
            buildPlaybackChrome: _chrome,
            child: child,
          ),
        );
    final dj = _dj;
    if (dj == null) return shell(widget.child);
    return ListenableProvider<DesktopQueueDjVisit>.value(
      value: dj,
      child: ListenableBuilder(
          listenable: dj,
          child: widget.child,
          builder: (context, child) => shell(child!)),
    );
  }
}
