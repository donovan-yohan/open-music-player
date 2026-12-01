part of 'signed_queue_played_test.dart';

const _bound = _signed && _played;
const _keychain = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');

void _bootstrapProbes(TestWidgetsFlutterBinding binding) {
  test('bootstrap takes and restores secure-storage platform ownership',
      () async {
    final original = FlutterSecureStoragePlatform.instance;
    FlutterSecureStorage.setMockInitialValues({});
    final prior = FlutterSecureStoragePlatform.instance;
    addTearDown(() {
      try {
        expect(FlutterSecureStoragePlatform.instance, same(prior));
      } finally {
        FlutterSecureStoragePlatform.instance = original;
      }
    });

    final startup = await _StartupAuth.check(binding);
    final f = await _Fixture.create(binding, startup: startup);
    expect(await f.activate(), _signed);
    expect(f.tickets[1] != null, _bound);
  });

  for (final mode in [
    'app owner',
    'ordinary omitted owner',
    'no cache',
    'non-macOS'
  ]) {
    test('bootstrap gates: $mode', () async {
      final startup = await _StartupAuth.check(binding);
      if (mode == 'non-macOS') {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
      }
      final bindOwner = mode != 'ordinary omitted owner';
      final hasCache = mode != 'no cache';
      final f = await _Fixture.create(binding,
          startup: startup, bindAuth: bindOwner, cacheAvailable: hasCache);
      final signedAvailable = _signed && hasCache && mode != 'non-macOS';
      final capture = signedAvailable && _played && bindOwner;
      // Boot's existing currentAccountId read during ordinary queue setup is
      // separate from Played. An ordinary Play/Pause must not ask for another.
      expect(f.state.isPlaying, isTrue);
      final reads = startup.reads('access_token');
      expect(reads, 1);
      await f.state.pause();
      await f.state.play();
      expect(startup.reads('access_token'), reads);
      expect(f.calls, isEmpty);
      final malformed = await f.state.loadSignedQueuePeer('absent',
          routeCurrent: () => true, selectionCurrent: () => true);
      expect(malformed, isNull);
      expect(startup.reads('access_token'), reads);
      expect(await f.activate(), signedAvailable);
      expect(startup.reads('access_token') - reads, 0);
      expect(f.tickets.values.whereType<String>().length, capture ? 1 : 0);
      expect(f.state.signedQueuePlayedOccurrences, isEmpty);
      await f.list();
      if (!capture) expect(f.journalCalls, isEmpty);
    });
  }

  test('bootstrap omitted-owner control: ordinary wire and login stay live',
      () async {
    final startup = await _StartupAuth.check(binding);
    final f = await _Fixture.create(binding, startup: startup, bindAuth: false);
    final reads = startup.reads('access_token');
    expect(await f.activate(), _signed);
    expect(startup.reads('access_token'), reads);
    expect(f.tickets.values.whereType<String>(), isEmpty);
    expect((await startup.api.get<Object?>('/library')).statusCode, 200);
    final login = startup.loginB();
    final drain = f.state.accountRetirement;
    expect(await login, isTrue);
    await drain;
    expect(startup.committedAccount, 'B');
    expect((await startup.api.get<Object?>('/library')).statusCode, 200);
    expect(startup.requests,
        ['/auth/refresh', '/library', '/auth/login', '/library']);
    expect(f.journalCalls, isEmpty);
  });

  if (!_bound) return;

  test('bootstrap saved bytes are unbound until cold AuthState refresh commits',
      () async {
    final startup = _StartupAuth.mount(binding);
    final refresh = startup.refreshReply = _Hold();
    final scope = startup.storage.captureSession();
    expect(await startup.accountId(), 'saved-not-admitted');
    expect(startup.storage.acceptedPlayedAccountIdFor(scope), isNull);
    final checking = startup.auth.checkAuthStatus();
    addTearDown(() async {
      refresh.open();
      await checking;
    });
    await refresh.entered.future.timeout(const Duration(seconds: 2));
    expect(startup.auth.status, AuthStatus.checking);
    final f = await _Fixture.create(binding, startup: startup);
    final reads = startup.reads('access_token');
    expect(await f.activate(), isTrue);
    expect(f.tickets[1], isNull);
    expect(startup.reads('access_token'), reads);
    expect(f.journalCalls, isEmpty);
    expect(startup.storage.acceptedPlayedAccountIdFor(scope), isNull);
    await f.list();
    String? notified;
    startup.auth.addListener(() {
      if (startup.auth.status == AuthStatus.authenticated) {
        notified = startup.storage.acceptedPlayedAccountIdFor(scope);
      }
    });
    refresh.open();
    await checking;
    expect(startup.requests, ['/auth/refresh']);
    expect(startup.auth.status, AuthStatus.authenticated);
    expect(notified, 'A');
    expect(startup.storage.acceptedPlayedAccountIdFor(scope), 'A');
    expect(f.state.signedQueuePlayedOccurrences, isEmpty);
    f.token = _nextToken;
    await _proveFreshCredit(f, startup);
  });

  test('bootstrap rejected cold refresh does not admit persisted ID', () async {
    final startup = _StartupAuth.mount(binding)..rejectRefresh = true;
    final scope = startup.storage.captureSession();
    expect(await startup.accountId(), 'saved-not-admitted');
    await startup.auth.checkAuthStatus();
    expect(startup.requests, ['/auth/refresh']);
    expect(startup.auth.status, AuthStatus.unauthenticated);
    expect(scope.isCurrent, isFalse);
    expect(startup.storage.acceptedPlayedAccountIdFor(scope), isNull);
    final f = await _Fixture.create(binding, startup: startup);
    final reads = startup.reads('access_token');
    expect(await f.activate(), isTrue);
    expect(startup.reads('access_token'), reads);
    expect(f.tickets[1], isNull);
    await f.list();
    expect(f.journalCalls, isEmpty);
  });

  test('bootstrap same-owner 401 rotation preserves a held Played receipt',
      () async {
    final startup = await _StartupAuth.check(binding);
    final f = await _Fixture.create(binding, startup: startup);
    final gate = _Gate(f);
    expect(await f.activate(), isTrue);
    final held = await gate.take('playedRead');
    final scope = startup.storage.captureSession();
    final rotated = '${_StartupAuth._jwt('A')}-rotated';
    startup.refreshedAccess = rotated;
    startup.expireLibraryOnce = true;
    expect((await startup.api.get<Object?>('/library')).statusCode, 200);
    expect(startup.requests,
        ['/auth/refresh', '/library', '/auth/refresh', '/library']);
    expect(startup.libraryAuthorization,
        ['Bearer ${_StartupAuth._jwt('A')}', 'Bearer $rotated']);
    expect(startup.auth.status, AuthStatus.authenticated);
    expect(startup.storage.acceptedPlayedAccountIdFor(scope), 'A');
    await f.list();
    held.complete(_page(_finalToken,
        epoch: 1,
        finished: true,
        receipts: [_receipt(1, ticket: f.tickets[1]!)]));
    final ack = await gate.take('playedAck');
    expect(ack.call.fields,
        {'token': _finalToken, 'outputEpoch': 1, 'through': 1, 'final': true});
    expect(f.state.signedQueuePlayedOccurrences.single.queueItemId,
        f.state.snapshot.cues.single.queueItemId);
    ack.successAck();
    await gate.expectStopped(_finalToken);
  });

  for (final invalid in {
    'missing': _StartupAuth._payload({}),
    'malformed': 'fixture.!.not-a-valid-payload',
    'conflicting': _StartupAuth._jwt('foreign'),
  }.entries) {
    test(
        'bootstrap ${invalid.key} rotation cannot redirect a held Played receipt',
        () async {
      final startup = await _StartupAuth.check(binding);
      final f = await _Fixture.create(binding, startup: startup);
      final gate = _Gate(f);
      expect(await f.activate(), isTrue);
      final held = await gate.take('playedRead');
      final scope = startup.storage.captureSession();
      startup.refreshedAccess = invalid.value;
      expect(await startup.api.refreshSession(), isTrue);
      expect(scope.isCurrent, isTrue);
      expect(startup.auth.status, AuthStatus.authenticated);
      expect(startup.storage.acceptedPlayedAccountIdFor(scope), isNull);
      expect((await startup.api.get<Object?>('/library')).statusCode, 200);
      expect(startup.libraryAuthorization.single, 'Bearer ${invalid.value}');
      // Even a later token naming A cannot reopen an inconsistent epoch.
      startup.refreshedAccess = _StartupAuth._jwt('A');
      expect(await startup.api.refreshSession(), isTrue);
      expect(startup.storage.acceptedPlayedAccountIdFor(scope), isNull);
      await f.list();
      held.complete(_page(_finalToken,
          epoch: 1,
          finished: true,
          receipts: [_receipt(1, ticket: f.tickets[1]!)]));
      final ack = await gate.take('playedAck');
      expect(ack.call.fields, {
        'token': _finalToken,
        'outputEpoch': 1,
        'through': 1,
        'final': true
      });
      expect(f.state.signedQueuePlayedOccurrences, isEmpty);
      ack.successAck();
      await gate.expectStopped(_finalToken);
      f.token = _nextToken;
      final reads = startup.reads('access_token');
      expect(await f.activate(), isTrue);
      expect(f.tickets[2], isNull);
      expect(startup.reads('access_token'), reads);
      await f.list();
      expect(f.journalCalls.where((c) => c.fields['token'] == _nextToken),
          isEmpty);
    });
  }

  test(
      'bootstrap missing first identity cannot be inferred from a later rotation',
      () async {
    final startup = _StartupAuth.mount(binding)
      ..refreshedAccess = _StartupAuth._payload({'sub': 'not-user-id'});
    await startup.auth.checkAuthStatus();
    expect(startup.auth.status, AuthStatus.authenticated);
    final scope = startup.storage.captureSession();
    expect(startup.storage.acceptedPlayedAccountIdFor(scope), isNull);
    startup.refreshedAccess = _StartupAuth._jwt('A');
    expect(await startup.api.refreshSession(), isTrue);
    expect(startup.storage.acceptedPlayedAccountIdFor(scope), isNull);
    final f = await _Fixture.create(binding, startup: startup);
    expect(await f.activate(), isTrue);
    expect(f.tickets[1], isNull);
    await f.list();
    expect(f.journalCalls, isEmpty);
  });

  test('bootstrap foreign, failed, stale, and logged-out scopes cannot project',
      () async {
    final startup = await _StartupAuth.check(binding);
    final storage = startup.storage;
    final a = storage.captureSession();
    final foreign = SecureStorage(tokenStorage: _CredentialMemory());
    await foreign.saveTokens(
        accessToken: _StartupAuth._jwt('foreign'), refreshToken: 'fixture');
    expect(
        storage.acceptedPlayedAccountIdFor(foreign.captureSession()), isNull);
    expect(foreign.acceptedPlayedAccountIdFor(a), isNull);

    // This refresh's real save partially lands and fails. Neither its returned
    // token nor the revoked A scope can become a Played owner.
    startup.refreshedAccess = _StartupAuth._jwt('foreign');
    startup.failNextAccessWrite = true;
    await expectLater(
        startup.api.refreshSession(), throwsA(isA<PlatformException>()));
    expect(a.isCurrent, isFalse);
    expect(storage.acceptedPlayedAccountIdFor(a), isNull);
    expect(
        storage.acceptedPlayedAccountIdFor(storage.captureSession()), isNull);
    expect(startup.committedAccount, isNull);

    final seen = <String?>[];
    void changed() =>
        seen.add(storage.acceptedPlayedAccountIdFor(storage.captureSession()));
    storage.sessionChanges.addListener(changed);
    addTearDown(() => storage.sessionChanges.removeListener(changed));
    expect(
        await startup.auth.register(
            email: 'generated-C', password: 'generated', username: 'generated'),
        isTrue);
    final c = storage.captureSession();
    expect(
        seen.last, 'C'); // exact ID already visible inside the storage callback
    expect(startup.auth.status, AuthStatus.authenticated);
    final held = startup.refreshReply = _Hold();
    final stale = startup.api.refreshSession();
    addTearDown(() async {
      held.open();
      await stale;
    });
    await held.entered.future.timeout(const Duration(seconds: 2));
    expect(await startup.loginB(), isTrue);
    final b = storage.captureSession();
    expect(seen.last, 'B');
    expect(storage.acceptedPlayedAccountIdFor(c), isNull);
    held.open();
    expect(await stale, isFalse);
    expect(storage.acceptedPlayedAccountIdFor(b), 'B');
    expect(await startup.accountId(), 'B');

    final logout = startup.auth.logout();
    expect(storage.acceptedPlayedAccountIdFor(b), isNull);
    expect(seen.last, isNull); // revoke before logout can notify or drain
    await logout;
    expect(startup.auth.status, AuthStatus.unauthenticated);
    expect(startup.committedAccount, isNull);
    expect(
        storage.acceptedPlayedAccountIdFor(storage.captureSession()), isNull);
  });

  for (final publishFirst in [true, false]) {
    test(
        'bootstrap rearm: credentials ${publishFirst ? 'before' : 'after'} playback drain',
        () async {
      final startup = await _StartupAuth.check(binding);
      final f = await _Fixture.create(binding, startup: startup);
      expect(await f.activate(), isTrue);
      expect(f.tickets[1], isNotNull);
      final a = startup.storage.captureSession();
      final close = _Hold();
      final loginReply = _Hold();
      startup.loginReply = loginReply;
      f.transportHook = (call) async {
        if (call.method == 'close' &&
            f.token == _finalToken &&
            !close.entered.isCompleted) {
          await close.pause();
        }
        return null;
      };
      final login = startup.loginB();
      final drain = f.state.accountRetirement;
      addTearDown(() async {
        loginReply.open();
        close.open();
        await login;
        await drain;
      });
      var retired = false;
      unawaited(drain.then((_) => retired = true));
      expect(a.isCurrent, isFalse);
      await close.entered.future.timeout(const Duration(seconds: 2));
      await loginReply.entered.future.timeout(const Duration(seconds: 2));
      final old = f.state.snapshot.cues.single.queueItemId;
      if (publishFirst) {
        loginReply.open();
        expect(await login, isTrue);
        expect(startup.committedAccount, 'B');
        expect(retired, isFalse);
        final reads = startup.reads('access_token');
        var staged = false;
        final attempt = f.activate().then((result) {
          staged = true;
          return result;
        });
        await auth_fixture.turn();
        expect(staged, isFalse);
        expect(f.count('prepare'), 1);
        expect(startup.reads('access_token'), reads);
        close.open();
        await drain;
        expect(await attempt, isFalse);
        expect(f.count('prepare'), 1);
        expect(startup.reads('access_token'), reads);
      } else {
        close.open();
        await drain;
        expect(startup.auth.isLoading, isTrue);
        expect(startup.committedAccount, 'A');
        expect(startup.storage.captureSession().isCurrent, isFalse);
        loginReply.open();
        expect(await login, isTrue);
      }
      expect(f.state.queue, isEmpty);
      expect(f.closed, {_finalToken});
      expect(f.state.signedQueuePlayedOccurrences, isEmpty);
      expect(startup.storage.captureSession().isCurrent, isTrue);
      expect(await startup.accountId(), 'B');
      f.token = _nextToken;
      await f.queue(duplicates: false);
      expect(f.state.snapshot.cues.single.queueItemId, isNot(old));
      await _proveFreshCredit(f, startup);
      // ignore: avoid_print
      print(
          'PLAYED_BOOTSTRAP rearm credentials=${publishFirst ? 'before' : 'after'} drain ticket=true credit=1');
    });
  }

  test('bootstrap signed Prepare bypasses a held ordinary keychain read',
      () async {
    final startup = await _StartupAuth.check(binding);
    final f = await _Fixture.create(binding, startup: startup);
    final hold = startup.holdNextRead('refresh_token');
    final occupying = startup.storage.getRefreshToken();
    addTearDown(() async {
      hold.open();
      await occupying;
    });
    await hold.entered.future.timeout(const Duration(seconds: 2));
    final before = startup.reads('access_token');
    final measured = await _firstPrepare(f, hold);
    expect(measured, Duration.zero);
    expect(hold.returned.isCompleted, isFalse);
    expect(f.tickets[1], isNotNull);
    expect(startup.reads('access_token'), before);
    hold.open();
    expect(await occupying, 'synthetic-refresh');
    // FIFO barrier: a secretly queued optional read must not land later.
    expect(await startup.accountId(), 'A');
    expect(startup.reads('access_token') - before, 1);
    expect(f.state.signedQueuePlayedOccurrences, isEmpty);
    await f.list();
  });

  test(
      'bootstrap held first credential capture: admission requires ordinary auth isolation',
      () async {
    final startup = await _StartupAuth.check(binding, applicationOwner: true);
    final f = await _Fixture.create(binding, startup: startup);
    final hold = startup.holdNextRead('access_token');
    final before = startup.reads('access_token');
    final measured = await _firstPrepare(f, hold);
    final optionalReads = startup.reads('access_token') - before;
    final ticket = f.tickets[1];
    // If Played consumed the trap (predecessor), keep that read held throughout
    // ordinary auth. Otherwise leave no trap for the ordinary API's own read.
    final optionalReadHeld =
        hold.entered.isCompleted && !hold.returned.isCompleted;
    startup.disarmRead('access_token', hold);
    final ordinary = startup.api.get<Object?>('/library').then<Object?>(
        (reply) => reply.statusCode,
        onError: (Object _) => 'retired');
    var ordinaryCompleted = false;
    unawaited(ordinary.then((result) => ordinaryCompleted = result == 200));
    if (!optionalReadHeld) await ordinary.timeout(const Duration(seconds: 2));
    final ordinaryReachedWire = startup.requests.contains('/library');

    final login = startup.loginB();
    final drain = f.state.accountRetirement;
    addTearDown(() async {
      hold.open();
      await ordinary;
      await login;
      await drain;
    });
    await startup.loginResponded.future.timeout(const Duration(seconds: 2));
    await drain;
    if (!optionalReadHeld) {
      expect(await ordinary, 200);
      expect(await login, isTrue);
    } else {
      await auth_fixture.turn();
    }
    final loginCommitted =
        startup.committedAccount == 'B' && !startup.auth.isLoading;
    expect(f.state.queue, isEmpty);
    expect(f.state.signedQueuePlayedOccurrences, isEmpty);
    hold.open();
    if (optionalReadHeld) await hold.returned.future;
    expect(await login, isTrue);
    expect(await startup.accountId(), 'B');
    expect((await startup.api.get<Object?>('/library')).statusCode, 200);
    expect(f.state.signedQueuePlayedOccurrences, isEmpty);
    // ignore: avoid_print
    print('PLAYED_ISOLATION prepareAtMs=${measured.inMilliseconds} '
        'optionalReads=$optionalReads ticket=${ticket != null} '
        'optionalReadHeld=$optionalReadHeld ordinaryDispatched=$ordinaryReachedWire '
        'ordinaryCompleted=$ordinaryCompleted loginCommitted=$loginCommitted');
    expect((
      ordinaryReachedWire,
      ordinaryCompleted,
      loginCommitted
    ), (
      true,
      true,
      true
    ), reason: 'Played must not occupy the ordinary auth lane');
    expect(measured, Duration.zero);
    expect(optionalReads, 0);
    expect(hold.entered.isCompleted, isFalse);
    expect(ticket, isNotNull);
    f.token = _nextToken;
    await f.queue(duplicates: false);
    await _proveFreshCredit(f, startup);
  });
}

Future<void> _proveFreshCredit(_Fixture f, _StartupAuth startup) async {
  final before = startup.reads('access_token');
  final gate = _Gate(f);
  expect(await f.activate(), isTrue);
  expect(startup.reads('access_token'), before);
  final ticket = f.tickets[2];
  expect(ticket, isNotNull);
  final read = await gate.take('playedRead');
  expect(read.call.fields['token'], _nextToken);
  read.complete(_page(_nextToken,
      epoch: 1, receipts: [_receipt(1, generation: 2, ticket: ticket)]));
  final ack = await gate.take('playedAck');
  expect(ack.call.fields['through'], 1);
  expect(f.state.signedQueuePlayedOccurrences.single.queueItemId,
      f.state.snapshot.cues.single.queueItemId);
  // Complete the exact final tuple so the fixture leaves no live mailbox.
  ack.successAck();
  final finalRead = await gate.take('playedRead');
  await f.list();
  finalRead.complete(_page(_nextToken, epoch: 1, acked: 1, finished: true));
  final finalAck = await gate.take('playedAck');
  expect(finalAck.call.fields,
      {'token': _nextToken, 'outputEpoch': 1, 'through': 1, 'final': true});
  finalAck.successAck();
}

Future<Duration> _firstPrepare(_Fixture f, _Hold hold) async {
  final deadline = _FixtureDeadline();
  final dispatch = Completer<Duration>();
  f.transportHook = (call) {
    if (call.method == 'prepare' && !dispatch.isCompleted) {
      dispatch.complete(deadline.elapsed);
    }
    return null;
  };
  final activating = deadline.around(f.activate);
  addTearDown(() async {
    hold.open();
    deadline.advance(const Duration(milliseconds: 300));
    await activating;
  });
  await Future.any([deadline.armed.future, dispatch.future])
      .timeout(const Duration(seconds: 2));
  if (!deadline.armed.isCompleted) {
    expect(await activating, isTrue);
    return await dispatch.future;
  }
  deadline.advance(const Duration(milliseconds: 299));
  await auth_fixture.turn();
  expect(f.count('prepare'), 0);
  expect(dispatch.isCompleted, isFalse);
  deadline.advance(const Duration(milliseconds: 1));
  final sentAt = await dispatch.future.timeout(const Duration(seconds: 2));
  expect(sentAt, const Duration(milliseconds: 300));
  expect(await activating, isTrue);
  expect(f.count('prepare'), 1);
  expect(f.tickets[1], isNull);
  expect(f.journalCalls, isEmpty);
  return sentAt;
}

// Only the actual Future.timeout timer is moved onto the fixture clock.
// All other timers, full secure storage serialization, and WAV IO stay real.
final class _FixtureDeadline implements Timer {
  final armed = Completer<void>();
  Duration elapsed = Duration.zero;
  Zone? _zone;
  void Function()? _fire;
  @override
  int tick = 0;
  @override
  bool get isActive => _fire != null;
  @override
  void cancel() => _fire = null;

  Future<T> around<T>(Future<T> Function() run) =>
      runZoned(run, zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
        if (duration != const Duration(milliseconds: 300)) {
          return parent.createTimer(zone, duration, callback);
        }
        expect(armed.isCompleted, isFalse);
        _zone = zone;
        _fire = callback;
        armed.complete();
        return this;
      }));

  void advance(Duration delta) {
    elapsed += delta;
    final callback = _fire;
    if (elapsed >= const Duration(milliseconds: 300) && callback != null) {
      cancel();
      tick++;
      _zone!.runGuarded(callback);
    }
  }
}

final class _Hold {
  final entered = Completer<void>();
  final _release = Completer<void>();
  final returned = Completer<void>();
  Future<void> pause() async {
    entered.complete();
    await _release.future;
    returned.complete();
  }

  void open() {
    if (!_release.isCompleted) _release.complete();
  }
}

final class _StartupAuth {
  _StartupAuth({required bool applicationOwner})
      : storage = applicationOwner
            ? SecureStorage(storage: applicationSecureStorage())
            : SecureStorage(
                tokenStorage:
                    SecureTokenStorage(storage: applicationSecureStorage()));
  // Normal fixture cases get a fresh session owner (independent cold runs).
  // The isolation case also exercises the application's shared default owner.
  final SecureStorage storage;
  late final ApiClient api;
  late final AuthState auth;
  final requests = <String>[];
  final loginResponded = Completer<void>();
  final _reads = <String, int>{};
  final _holds = <String, _Hold>{};
  _Hold? loginReply, refreshReply;
  bool rejectRefresh = false;
  bool expireLibraryOnce = false;
  final libraryAuthorization = <Object?>[];
  bool failNextAccessWrite = false;
  String refreshedAccess = _jwt('A');
  final _values = <String, String>{
    'access_token': _jwt('saved-not-admitted'),
    'refresh_token': 'synthetic-refresh',
  };

  static Future<_StartupAuth> check(TestWidgetsFlutterBinding binding,
      {bool applicationOwner = false}) async {
    final s = mount(binding, applicationOwner: applicationOwner);
    await s.auth.checkAuthStatus();
    expect(s.auth.status, AuthStatus.authenticated);
    expect(s.requests, ['/auth/refresh']);
    expect(s.committedAccount, 'A');
    return s;
  }

  static _StartupAuth mount(TestWidgetsFlutterBinding binding,
      {bool applicationOwner = false}) {
    final s = _StartupAuth(applicationOwner: applicationOwner);
    // Own the platform implementation as well as its channel: a previously
    // installed adapter need not dispatch to this fixture's messenger.
    final previous = FlutterSecureStoragePlatform.instance;
    FlutterSecureStoragePlatform.instance = MethodChannelFlutterSecureStorage();
    binding.defaultBinaryMessenger
        .setMockMethodCallHandler(_keychain, s._keychainCall);
    addTearDown(() {
      binding.defaultBinaryMessenger.setMockMethodCallHandler(_keychain, null);
      FlutterSecureStoragePlatform.instance = previous;
    });
    s.api = auth_fixture.client(s.storage, auth_fixture.Wire((request) async {
      s.requests.add(request.path);
      switch (request.path) {
        case '/auth/refresh':
          final access = s.refreshedAccess;
          await s.refreshReply?.pause();
          return s.rejectRefresh
              ? auth_fixture.reply({}, 401)
              : auth_fixture.reply(_reply(access));
        case '/auth/login':
          expect(request.data['email'], 'generated-B');
          await s.loginReply?.pause();
          s.loginResponded.complete();
          return auth_fixture.reply(_reply(_jwt('B')));
        case '/auth/register':
          return auth_fixture.reply(_reply(_jwt('C')), 201);
        case '/auth/logout':
          return auth_fixture.reply({});
        case '/library':
          final bearer = request.headers['Authorization'];
          s.libraryAuthorization.add(bearer);
          expect(bearer, 'Bearer ${s._values['access_token']}');
          if (s.expireLibraryOnce) {
            s.expireLibraryOnce = false;
            return auth_fixture.reply({}, 401);
          }
          return auth_fixture.reply({'tracks': []});
        default:
          throw StateError('Unexpected fixture route: ${request.path}');
      }
    }));
    s.auth = AuthState(
        authService: AuthService(
            api: s.api,
            storage: s.storage,
            biometricUnlockService: auth_fixture.NoBiometrics()));
    addTearDown(s.auth.dispose);
    return s;
  }

  void bind(PlaybackState state) {
    final unbind =
        bindPlaybackAccountRetirement(authState: auth, playbackState: state);
    addTearDown(unbind);
  }

  String? get committedAccount =>
      accountIdFromAccessToken(_values['access_token']);
  Future<String?> accountId() async =>
      accountIdFromAccessToken(await storage.getAccessToken());
  Future<bool> loginB() =>
      auth.login(email: 'generated-B', password: 'generated');
  int reads(String key) => _reads[key] ?? 0;
  void disarmRead(String key, _Hold hold) {
    if (identical(_holds[key], hold)) _holds.remove(key);
  }

  _Hold holdNextRead(String key) {
    expect(_holds.containsKey(key), isFalse);
    final hold = _holds[key] = _Hold();
    addTearDown(hold.open);
    return hold;
  }

  Future<Object?> _keychainCall(MethodCall call) async {
    final args = Map<String, dynamic>.from(call.arguments as Map);
    final qualifiedKey = args['key'] as String;
    final key = qualifiedKey.split(':').first;
    expect(qualifiedKey, '$key:${ApiClient.baseUrl}');
    // The plugin selects options using dart:io Platform, not Flutter's
    // target-platform override used above to exercise the signed Queue gates.
    if (Platform.isMacOS) {
      expect(args['options']['useDataProtectionKeyChain'], 'false');
    } else if (Platform.isLinux) {
      expect(args['options'], isEmpty);
    }
    switch (call.method) {
      case 'read':
        _reads.update(key, (value) => value + 1, ifAbsent: () => 1);
        final captured = _values[key];
        await _holds.remove(key)?.pause();
        return captured;
      case 'write':
        if (key == 'access_token' && failNextAccessWrite) {
          failNextAccessWrite = false;
          throw PlatformException(code: 'fixture_write_failed');
        }
        _values[key] = args['value'] as String;
        return null;
      case 'delete':
        _values.remove(key);
        return null;
      default:
        throw MissingPluginException(call.method);
    }
  }

  static Map<String, String> _reply(String access) =>
      {'accessToken': access, 'refreshToken': 'synthetic-refresh'};
  static String _jwt(String id) => _payload({'user_id': id});
  static String _payload(Map<String, Object?> claims) =>
      'fixture.${base64Url.encode(utf8.encode(jsonEncode(claims)))}.fixture';
}
