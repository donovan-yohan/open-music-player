part of 'macos_signed_queue_transport.dart';

final class _StemSource {
  const _StemSource(this.pin, this.origin);
  static _StemSource? capture(int track, PlaybackCacheLease pin,
      _QueueDeckExtent extent, MixClip? clip) {
    if (extent.derived ||
        extent.rateHz != 48000 ||
        !supportsSignedQueueStemExtent(extent.frames, pin.sizeBytes)) {
      return null;
    }
    final binding = clip?.signedSource;
    if (binding != null && binding.trackId != track) return null;
    return _StemSource(
        pin,
        extent.publicationSource ??
            (binding == null
                ? null
                : (
                    revision: binding.sourceRevision,
                    scope: binding.authScope
                  )));
  }

  final PlaybackCacheLease pin;
  final ({String revision, AuthSessionScope scope})? origin;
}

extension DesktopDjStemDiscovery on DesktopDjSourceSnapshot {
  _StemSource? get _stemSource => key.rendition is _WaveformIdentity
      ? (key.rendition as _WaveformIdentity)._stemSource
      : null;
  bool get supportsStemDiscovery => _stemSource != null;

  /// A read-only join of the exact original pin and current authenticated
  /// publication. Never signs member URLs, requests separation or arms audio.
  Future<MeasuredStemPublication?> discoverStemPublication(
      ApiClient api,
      AuthSessionScope account,
      CancelToken intent,
      bool Function() assigned) async {
    final src = _stemSource;
    if (src == null) return null;
    final origin = src.origin;
    bool current() =>
        !intent.isCancelled &&
        assigned() &&
        api.acceptsAuthSession(account) &&
        (origin == null || api.acceptsAuthSession(origin.scope));
    if (!current()) return null;
    String? revision = origin?.revision;
    if (revision == null) {
      // Older local Queue entries may have only their cache pin. The current
      // signer may identify a candidate, never substitute for byte equality.
      final binding = await SignedAudioUrlService(api)
          .discoverBinding(key.sourceId, account, intent, current);
      if (!current() ||
          binding == null ||
          !api.acceptsAuthSession(binding.authScope)) {
        return null;
      }
      revision = binding.sourceRevision;
    }
    final response = await api.sessionRequest<Object?>(
        account, '/tracks/${key.sourceId}/stems',
        method: 'GET',
        queryParameters: {
          'sourceRevision': revision,
          'channelSet': PreparedStemManifest.hybridChannelSet,
          'includeUrls': '0'
        },
        cancelToken: intent,
        stillCurrent: current,
        retryAuthentication: false,
        followRedirects: false);
    final body = response.data;
    if (!current() ||
        response.statusCode != 200 ||
        body is! Map ||
        body['sourceFileHash'] is! String) {
      return null;
    }
    final evidence = MeasuredStemPublication.fromScopedMetadata(body,
        track: key.sourceId,
        revision: revision,
        sourceHash: body['sourceFileHash'] as String,
        frames: extent.frames);
    if (evidence == null) return null;
    // Most tracks have no measurement. Only hash a complete local original
    // when the server actually returned a supported candidate for comparison.
    final digest =
        await readSignedQueueRawSha256(src.pin, extent.frames, current);
    return current() && evidence.sourceHash == 'sha256:$digest'
        ? evidence
        : null;
  }
}

const signedQueueStemRoles = ['vocals', 'melody', 'bass', 'kick', 'perc'];

/// Opens only the exact publication observed on the authenticated assignment.
/// The application always loads its signed bundle image. A standalone decoder
/// replay may supply its own verified-asset store and reader image.
final class SignedQueueStemReader {
  SignedQueueStemReader(
      {required this.assets, required this.decoderLibrary, this.now});
  static final bundled = SignedQueueStemReader(
      assets: PreparedStemAssets(rootDirectory: Directory.systemTemp),
      decoderLibrary:
          '${File(Platform.resolvedExecutable).parent.parent.path}/Frameworks/libsoundq_device.dylib');
  final PreparedStemAssets assets;
  final String decoderLibrary;
  final DateTime Function()? now;

  Future<NativeStemDecoder> open(
      ApiClient api,
      AuthSessionScope account,
      CancelToken intent,
      MeasuredStemPublication entry,
      String measuredHash,
      int extent,
      bool Function() current,
      {void Function()? onPublicationChanged}) async {
    final track = entry.trackId;
    void guard() {
      if (!current() ||
          !api.acceptsAuthSession(account) ||
          intent.isCancelled) {
        throw StateError('Stem acquisition retired');
      }
    }

    guard();
    if (!entry.pinnedProducer ||
        entry.frames != extent ||
        entry.sourceHash != measuredHash) {
      throw StateError('Unqualified signed source');
    }
    final binding = await SignedAudioUrlService(api)
        .discoverBinding(track, account, intent, current);
    guard();
    if (binding == null ||
        binding.trackId != track ||
        binding.sourceRevision != entry.revision ||
        !api.acceptsAuthSession(binding.authScope)) {
      throw StateError('Signed playback revision changed');
    }
    final PreparedStemManifest manifest;
    try {
      manifest = await StemsService(api).getObservedManifest(entry,
          originatingSession: account, slotIntent: intent, now: now?.call());
    } on ApiException catch (error) {
      if (error.statusCode == 409 &&
          error.errorCode == 'STEMS_PUBLICATION_CHANGED') {
        guard();
        onPublicationChanged?.call();
      }
      rethrow;
    }
    guard();
    if (!manifest.hasMeasuredReconstruction ||
        !manifest.pinnedProducer ||
        manifest.sampleFrames != extent ||
        entry.memberHashes.length != manifest.members.length ||
        !manifest.members.entries
            .every((m) => entry.memberHashes[m.key] == m.value.sha256) ||
        manifest.readSession != account) {
      throw StateError('Unqualified stem origin');
    }
    final lease = await assets.acquire(manifest, cancelToken: intent);
    final NativeStemDecoder decoder;
    try {
      guard();
      decoder = NativeStemDecoder(
          lease: lease,
          libraryPath: decoderLibrary,
          maxWindowFrames: 16384,
          cancelToken: intent);
    } finally {
      // Construction retains synchronously. The worker's close now owns the
      // final deletion, even when the visit retires before ready.
      await lease.release();
    }
    try {
      await decoder.ready;
      guard();
      return decoder;
    } catch (_) {
      await _closeStemDecoder(decoder);
      rethrow;
    }
  }
}

Future<void> _closeStemDecoder(NativeStemDecoder decoder) async {
  try {
    await decoder.close();
  } catch (error, stack) {
    FlutterError.reportError(FlutterErrorDetails(
        exception: error,
        stack: stack,
        library: 'signed Queue DJ',
        context: ErrorDescription('while closing a retired stem decoder')));
  }
}

extension MacosSignedQueueStemAdmission on MacosSignedQueueTransport {
  SignedQueueStemControls? captureEstimatedStems(
    Map<DesktopDjSlot, MeasuredStemPublication> publications,
    ApiClient api,
    Map<DesktopDjSlot, DesktopDjSourceSnapshot> sources,
    bool Function() visitCurrent,
  ) {
    final owner = _lease;
    if (owner == null ||
        owner.parked ||
        !owner._activated ||
        !visitCurrent() ||
        sources.isEmpty) {
      return null;
    }
    final scope = api.captureAuthSession();
    if (!api.acceptsAuthSession(scope)) return null;
    final pins = <DesktopDjSlot, PlaybackCacheLease>{};
    for (final entry in sources.entries) {
      final key = entry.value.key;
      final pin = switch (entry.key) {
        DesktopDjSlot.a => owner._primary?._pin ?? owner.original,
        DesktopDjSlot.b => owner._peer?._pin,
      };
      final extent = entry.key == DesktopDjSlot.a
          ? owner._primary?._extent ?? owner.extent
          : owner._peer?._extent;
      final clip = entry.key == DesktopDjSlot.a
          ? owner._primary?.clip ?? owner.clip
          : owner._peer?._queueClip;
      final binding = clip?.signedSource;
      if (binding != null &&
          (binding.sourceRevision != publications[entry.key]?.revision ||
              !api.acceptsAuthSession(binding.authScope))) {
        return null;
      }
      if (extent == null ||
          extent.derived ||
          pin == null ||
          !owner._pins.contains(pin) ||
          key.output != _WaveformIdentity(owner) ||
          key.rendition != _WaveformIdentity(pin) ||
          publications[entry.key]?.trackId != key.sourceId ||
          publications[entry.key]?.pinnedProducer != true ||
          entry.value.extent.rateHz != 48000) {
        return null;
      }
      pins[entry.key] = pin;
    }
    return SignedQueueStemControls._(
        owner,
        Map.unmodifiable(publications),
        api,
        scope,
        Map.unmodifiable(sources),
        pins,
        () => identical(_lease, owner) && !owner.parked && visitCurrent());
  }
}

/// A reversible stem attempt for a single visit. A write receipt is a
/// structural acknowledgement, not a report of audible wet samples.
final class SignedQueueStemControls {
  SignedQueueStemControls._(this._owner, this._publications, this._api,
      this._account, this._sources, this._pins, this._visitCurrent) {
    _account.changes.addListener(_observeAccount);
  }

  final _SignedQueue _owner;
  final Map<DesktopDjSlot, MeasuredStemPublication> _publications;
  final ApiClient _api;
  final AuthSessionScope _account;
  final Map<DesktopDjSlot, DesktopDjSourceSnapshot> _sources;
  final Map<DesktopDjSlot, PlaybackCacheLease> _pins;
  final bool Function() _visitCurrent;
  final _intent = CancelToken();
  final _decoders = <DesktopDjSlot, NativeStemDecoder>{};
  // Runner may have accepted capture even if its numeric attempt reply was
  // lost. Only this capture on this transport token may be withdrawn then.
  final _captureId = _newSignedQueueId();
  bool _captureSent = false;
  int? _attempt;
  bool _admitted = false;
  Timer? _refillTimer;
  final _pageEnds = <DesktopDjSlot, int>{};
  Future<void>? _rolling;
  bool _writing = false;
  bool get _current =>
      !_intent.isCancelled &&
      _visitCurrent() &&
      _api.acceptsAuthSession(_account);
  bool includes(DesktopDjSlot slot) => _current && _sources.containsKey(slot);
  bool allows(DesktopDjSlot slot) => _admitted && includes(slot);

  void _observeAccount() {
    if (!_current) retire();
  }

  void Function()? onRetired;
  void retire() {
    if (_intent.isCancelled) return;
    _intent.cancel('Queue stems retired');
    _refillTimer?.cancel();
    _account.changes.removeListener(_observeAccount);
    if (_captureSent) unawaited(_disable(_attempt));
    for (final decoder in _decoders.values) {
      unawaited(_closeStemDecoder(decoder));
    }
    _decoders.clear();
    final notify = onRetired;
    onRetired = null;
    notify?.call();
  }

  Future<void> _disable(int? attempt) async {
    try {
      await _owner._command('stemDisable', {
        if (attempt != null) 'attempt': attempt else 'captureId': _captureId,
      });
    } catch (_) {
      /* A retired/closed Runner lease can refuse this exact attempt. */
    }
  }

  Future<Map<Object?, Object?>> _call(String method, Map<String, Object> args,
      {int? attempt}) async {
    for (var i = 0; i < 24 && _current; ++i) {
      final reply = await _owner._command(method, {
        if (attempt != null) 'attempt': attempt,
        ...args,
      });
      if (reply['token'] != _owner._token) throw _SignedQueue._badReceipt();
      if (reply['status'] != 'busy') return reply;
      await Future<void>.delayed(const Duration(milliseconds: 12));
    }
    throw StateError('Queue stems unavailable');
  }

  Future<void> _submit(String method, Map<String, Object> args) async {
    final attempt = _attempt!;
    final submit = await _call(method, args, attempt: attempt);
    final sequence = submit['sequence'];
    if (submit['attempt'] != attempt ||
        submit['status'] != 'submitted' ||
        sequence is! int ||
        sequence <= 0) {
      throw _SignedQueue._badReceipt();
    }
    for (var i = 0; i < 24 && _current; ++i) {
      final read =
          await _call('stemObserve', {'sequence': sequence}, attempt: attempt);
      if (read['attempt'] != attempt || read['sequence'] != sequence) break;
      if (read['status'] == 'applied' && _current) return;
      if (read['status'] != 'pending') break;
      await Future<void>.delayed(const Duration(milliseconds: 12));
    }
    throw _SignedQueue._badReceipt();
  }

  Future<List<String>> _members(
      NativeStemDecoder decoder, int first, int count) async {
    final window = await decoder.readWindow(
        sourceStartFrame: first, frameCount: count, cancelToken: _intent);
    try {
      if (!_current ||
          window.frameCount != count ||
          window.sourceStartFrame != first) {
        throw StateError('Retired or incomplete stem window');
      }
      return [
        for (final role in signedQueueStemRoles)
          base64Encode(Uint8List.sublistView(window.channels[role]!))
      ];
    } finally {
      window.release();
    }
  }

  // Withdrawal releases the visit's input lane, not the decoder's file lease.
  // The background continuation still drains its resources and checks _current
  // before adopting a decoder or submitting anything else to Runner.
  Future<bool> start({void Function(DesktopDjSlot)? onPublicationChanged}) =>
      Future.any([
        _activate(onPublicationChanged),
        _intent.whenCancel.then((_) => false)
      ]);

  Future<bool> _activate(
      void Function(DesktopDjSlot)? onPublicationChanged) async {
    try {
      if (!_current) return false;
      _captureSent = true;
      final capture = await _call('stemCapture', {'captureId': _captureId});
      final id = capture['attempt'];
      if (capture['status'] != 'captured' || id is! int || id <= 0) {
        throw _SignedQueue._badReceipt();
      }
      if (!_current) {
        await _disable(id);
        return false;
      }
      _attempt = id;
      final slots = capture['slots'];
      if (slots is! List || slots.length != 2) throw _SignedQueue._badReceipt();
      for (final entry in _sources.entries) {
        final slot = slots[entry.key.index];
        final key = entry.value.key;
        final extent = entry.value.extent.frames;
        if (slot is! Map ||
            capture['outputStreamEpoch'] != key.outputEpoch ||
            slot['sourceId'] != key.sourceId ||
            slot['generation'] != key.generation ||
            slot['assignmentSequence'] != key.assignmentSequence ||
            slot['sourceFrames'] != extent ||
            slot['sourceRateHz'] != 48000 ||
            slot['traversalRevision'] is! int ||
            (slot['traversalRevision'] as int) < key.assignmentSequence) {
          throw _SignedQueue._badReceipt();
        }
        final cursor = slot['sourceFrame'];
        if (cursor is! num ||
            !cursor.isFinite ||
            cursor < 0 ||
            cursor >= extent) {
          throw _SignedQueue._badReceipt();
        }
        final pin = _pins[entry.key]!;
        final raw = await readSignedQueueRawSha256(pin, extent, () => _current);
        final decoder = await SignedQueueStemReader.bundled.open(
            _api,
            _account,
            _intent,
            _publications[entry.key]!,
            'sha256:$raw',
            extent,
            () => _current,
            onPublicationChanged: () => onPublicationChanged?.call(entry.key));
        if (!_current) {
          await _closeStemDecoder(decoder);
          throw StateError('Retired stem decoder');
        }
        _decoders[entry.key] = decoder;
      }
      // Network, verification and decoder open can outlive a complete page.
      // Sample the same attempt's live cursor only after both banks are ready.
      for (final entry in _sources.entries) {
        final extent = entry.value.extent.frames,
            decoder = _decoders[entry.key]!;
        final position = await _call('stemPosition', {}, attempt: id);
        final positions = position['frames'];
        if (position['status'] != 'current' ||
            position['attempt'] != id ||
            positions is! List ||
            positions.length != 2) {
          throw _SignedQueue._badReceipt();
        }
        final cursor = positions[entry.key.index];
        if (cursor is! num ||
            !cursor.isFinite ||
            cursor < 0 ||
            cursor >= extent) {
          throw _SignedQueue._badReceipt();
        }
        final first = max(0, cursor.floor() - 64);
        final count = (extent - first).clamp(0, 16384);
        final members = await _members(decoder, first, count);
        await _submit('stemBind', {
          'slot': entry.key.index,
          'firstFrame': first,
          'frames': count,
          'members': members
        });
        _pageEnds[entry.key] = first + count;
      }
      final armed = await _call('stemArm', {}, attempt: id);
      if (!_current ||
          armed['attempt'] != id ||
          armed['status'] != 'admitted') {
        throw _SignedQueue._badReceipt();
      }
      _admitted = true;
      _refillTimer = Timer.periodic(const Duration(milliseconds: 45), (_) {
        if (!_current) {
          retire();
          return;
        }
        if (_rolling != null || _writing) return;
        _rolling = _refill(id).whenComplete(() => _rolling = null);
      });
      return true;
    } catch (_) {
      retire();
      return false;
    }
  }

  Future<void> _refill(int attempt) async {
    try {
      final position = await _call('stemPosition', {}, attempt: attempt);
      final frames = position['frames'];
      if (!_current ||
          position['attempt'] != attempt ||
          position['status'] != 'current' ||
          frames is! List ||
          frames.length != 2) {
        throw StateError('Retired stem cursor');
      }
      for (final entry in _sources.entries) {
        final raw = frames[entry.key.index], extent = entry.value.extent.frames;
        if (raw is! num || !raw.isFinite || raw < 0 || raw >= extent) {
          throw StateError('Invalid stem cursor');
        }
        final end = _pageEnds[entry.key]!;
        if (end == extent || end - raw > 8192) continue;
        final first = max(0, raw.floor() - 64);
        final count = (extent - first).clamp(0, 16384);
        if (count < 2) continue;
        final members = await _members(_decoders[entry.key]!, first, count);
        await _submit('stemRefill', {
          'slot': entry.key.index,
          'firstFrame': first,
          'frames': count,
          'members': members
        });
        _pageEnds[entry.key] = first + count;
      }
    } catch (_) {
      retire();
    }
  }

  Future<bool> gain(DesktopDjSlot slot, int role, double value) async {
    if (!allows(slot) ||
        role < 0 ||
        role >= signedQueueStemRoles.length ||
        !value.isFinite ||
        value < 0 ||
        value > 1) {
      return false;
    }
    if (_writing) return false;
    _writing = true;
    try {
      await _rolling;
      if (!allows(slot)) return false;
      await _submit(
          'stemGain', {'slot': slot.index, 'role': role, 'gain': value});
      return true;
    } catch (_) {
      retire();
      return false;
    } finally {
      _writing = false;
    }
  }
}
