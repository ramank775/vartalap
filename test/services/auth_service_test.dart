/// AuthService is a thin wrapper: it persists OTP-verify output to
/// secure storage, restores it on boot, and drives the
/// authStateChange stream on login/logout. These tests exercise
/// exactly those behaviors against in-memory fakes.
library vartalap.services.auth_service_test;

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vartalap/services/auth_service.dart';
import 'package:vartalap_transport/vartalap_transport.dart';

void main() {
  test('missing account DB discards an orphan session before restoring it',
      () async {
    final storage = _InMemoryStorage(initial: {
      'v3.accesskey': 'old-access',
      'v3.refreshToken': 'old-refresh',
      'v3.user_id': 'a11ce0001',
      'v3.username': 'old_name',
      'v3.otpSessionId': 'old-otp',
      'v3.e2ee.wrappingKey.a11ce0001': 'old-key',
    });
    final client = _FakeAuthClient();
    final auth = AuthService(client: client, storage: storage);
    await auth.init(hasAccountDatabase: (id) async {
      expect(id, 'a11ce0001');
      return false;
    });
    expect(auth.isLoggedIn, isFalse);
    expect(auth.username, isNull);
    expect(client.currentRefreshToken, isNull);
    expect(await storage.read(key: 'v3.otpSessionId'), isNull);
    expect(client.revokeCallCount, 0,
        reason: 'startup must not need a network');
    await auth.dispose();
  });

  test('an existing account DB keeps its restored session', () async {
    final auth = AuthService(
        client: _FakeAuthClient(),
        storage: _InMemoryStorage(initial: {
          'v3.accesskey': 'old-access',
          'v3.user_id': 'a11ce0001'
        }));
    await auth.init(hasAccountDatabase: (_) async => true);
    expect(auth.currentUserId, 'a11ce0001');
    expect(auth.isLoggedIn, isTrue);
    await auth.dispose();
  });
  group('AuthService', () {
    test('failed account startup never publishes or retains a login', () async {
      final storage = _InMemoryStorage(initial: {'v3.otpSessionId': 'otp'});
      final client = _FakeAuthClient()
        ..verifyResult = const OtpVerifyResult(
          accesskey: 'fresh-access',
          refreshToken: 'fresh-refresh',
          userId: 'a11ce0001',
          accesskeyTtl: Duration(days: 30),
          refreshTokenTtl: Duration(days: 90),
          isNewUser: false,
        );
      final auth = AuthService(client: client, storage: storage);
      await auth.init();
      var closed = false;
      auth.onLogin = (_) async => throw StateError('crypto key unavailable');
      auth.onLogout = ({bool erase = false}) async => closed = true;
      await expectLater(
          auth.verifyOtp('+911234567890', '123456'), throwsStateError);
      expect(auth.isLoggedIn, isFalse);
      expect(await storage.read(key: 'v3.accesskey'), isNull);
      expect(await storage.read(key: 'v3.user_id'), isNull);
      expect(closed, isTrue);
      await auth.dispose();
    });
    test('init rehydrates a persisted session via AuthClient.restoreSession',
        () async {
      final storage = _InMemoryStorage(
        initial: {
          'v3.accesskey': 'sk_persisted_abc',
          'v3.user_id': 'a3f2e8c5d',
        },
      );
      final client = _FakeAuthClient();
      final auth = AuthService(client: client, storage: storage);

      expect(auth.isLoggedIn, isFalse); // pre-init
      await auth.init();
      expect(auth.isLoggedIn, isTrue);
      expect(client.currentAccesskey, 'sk_persisted_abc');
      expect(client.currentUserId, 'a3f2e8c5d');

      await auth.dispose();
    });

    test('init reads the storage once; one by one if that fails', () async {
      // each call unlocks the key again: 250 ms of a Pixel 10's every start
      for (final fails in [false, true]) {
        final storage = _InMemoryStorage(initial: {
          'v3.deviceId': 'device-1',
          'v3.accesskey': 'access',
          'v3.user_id': 'a11ce0001',
          'v3.username': 'alice',
          'v3.chosenPhones': '["+911234567890"]',
        })
          ..readAllFails = fails;
        final client = _FakeAuthClient();
        final auth = AuthService(client: client, storage: storage);
        await auth.init(hasAccountDatabase: (_) async => true);
        expect(auth.isLoggedIn, isTrue);
        expect(auth.username, 'alice');
        expect(auth.chosenPhones, ['+911234567890']);
        expect(await storage.read(key: 'v3.deviceId'), 'device-1',
            reason: 'never a new device because a read failed');
        if (!fails) expect(storage.reads, 2, reason: 'init once, and this');
        await auth.dispose();
      }
    });

    test('init is a no-op when no session is persisted', () async {
      final storage = _InMemoryStorage();
      final client = _FakeAuthClient();
      final auth = AuthService(client: client, storage: storage);

      await auth.init();
      expect(auth.isLoggedIn, isFalse);
      expect(client.currentAccesskey, isNull);

      await auth.dispose();
    });

    test('verifyOtp persists the session and emits true on authStateChange',
        () async {
      // Seed an in-flight OTP session so verifyOtp has a sessionId to
      // forward (AuthService restores this from storage during init).
      final storage = _InMemoryStorage(
        initial: {
          'v3.otpSessionId': 'otp_session_abc',
          'v3.otpPhone': '+911234567890',
        },
      );
      final client = _FakeAuthClient()
        ..verifyResult = const OtpVerifyResult(
          accesskey: 'sk_fresh_xyz',
          refreshToken: 'rt_xyz',
          userId: 'b7c1d2e3f',
          accesskeyTtl: Duration(days: 30),
          refreshTokenTtl: Duration(days: 90),
          isNewUser: false,
        );
      final auth = AuthService(client: client, storage: storage);
      await auth.init();

      final emissions = <bool>[];
      final sub = auth.authStateChange.listen(emissions.add);

      final result = await auth.verifyOtp('+911234567890', '123456');
      expect(result.userId, 'b7c1d2e3f');
      expect(auth.isLoggedIn, isTrue);

      // Session hit secure storage.
      expect(await storage.read(key: 'v3.accesskey'), 'sk_fresh_xyz');
      expect(await storage.read(key: 'v3.user_id'), 'b7c1d2e3f');

      // AuthClient session restored in-memory (transport adapters read
      // this immediately — no app restart needed).
      expect(client.currentAccesskey, 'sk_fresh_xyz');
      expect(client.currentUserId, 'b7c1d2e3f');

      // authStateChange fired with true.
      await _pumpEventQueue();
      expect(emissions, [true]);

      await sub.cancel();
      await auth.dispose();
    });

    test('resendOtp keeps the session; a gone one starts over', () async {
      final client = _FakeAuthClient();
      final auth = AuthService(client: client, storage: _InMemoryStorage());
      await auth.init();
      await auth.sendOtp('+911234567890');
      expect(client.calls, ['send']);

      await auth.resendOtp('+911234567890');
      expect(client.calls, ['send', 'resend otp-1 +911234567890']);

      client.resendStatus = 410;
      final again = await auth.resendOtp('+911234567890');
      expect(client.calls, [
        'send',
        'resend otp-1 +911234567890',
        'resend otp-1 +911234567890',
        'send',
      ]);
      expect(again.sessionId, 'otp-2');
      await auth.dispose();
    });

    test('sendOtp attests when it can and sends without it otherwise '
        '(decision 278)', () async {
      final client = _FakeAuthClient()..challenge = 'AAECAw';
      Uint8List? certified;
      final auth = AuthService(
        client: client,
        storage: _InMemoryStorage(),
        attest: (challenge) async {
          certified = challenge;
          return [
            Uint8List.fromList([1, 2]),
            Uint8List.fromList([3])
          ];
        },
      );
      await auth.init();
      await auth.sendOtp('+911234567890');
      expect(certified, [0, 1, 2, 3], reason: 'the decoded base64url nonce');
      expect(client.attestations.last, {
        'challenge': 'AAECAw',
        'chain': ['AQI=', 'Aw=='],
      });

      // a phone without hardware attestation still gets its code
      final unattested = AuthService(
        client: client,
        storage: _InMemoryStorage(),
        attest: (_) async => throw StateError('no attestation'),
      );
      await unattested.init();
      await unattested.sendOtp('+911234567890');
      expect(client.attestations.last, isNull);

      // so does one talking to an older server
      client.challenge = null;
      await auth.sendOtp('+911234567890');
      expect(client.attestations.last, isNull);
      expect(client.calls, ['send', 'send', 'send']);
      await auth.dispose();
      await unattested.dispose();
    });

    test(
        'the device registers its attestation key once per sign-in and signs '
        'its own JWT, kid + exp, renewed near expiry; never signed out '
        '(decisions 296, 297)', () async {
      final storage = _InMemoryStorage(initial: {
        'v3.accesskey': 'sk_live',
        'v3.user_id': 'c9d8e7f65',
      });
      final client = _FakeAuthClient()
        ..challenge = 'AAECAw'
        ..attestDeviceThrows = true;
      final signed = <String>[];
      final auth = AuthService(
        client: client,
        storage: storage,
        jwtKey: (_) async => [Uint8List.fromList([1])],
        jwtSign: (data) async {
          signed.add(utf8.decode(data));
          return Uint8List(64);
        },
      );
      await auth.init();
      final day0 = DateTime(2026, 12, 5, 9);
      await auth.attestOnLaunch(now: day0);
      expect(client.devicesAttested, 1, reason: 'an older server says no');
      expect(client.attestationJwt, isNull);

      client.attestDeviceThrows = false;
      await auth.attestOnLaunch(now: day0);
      expect(client.devicesAttested, 2);
      final jwt = client.attestationJwt!;
      Map<String, dynamic> part(int i) => jsonDecode(utf8.decode(
              base64Url.decode(base64Url.normalize(jwt.split('.')[i]))))
          as Map<String, dynamic>;
      expect(part(0), {'alg': 'ES256', 'typ': 'JWT', 'kid': 'kid-2'});
      final iat = day0.millisecondsSinceEpoch ~/ 1000;
      expect(part(1)['sub'], 'c9d8e7f65');
      expect(part(1)['did'], isNotEmpty);
      expect(part(1)['exp'], iat + 7 * 86400);
      expect(signed.single, jwt.substring(0, jwt.lastIndexOf('.')),
          reason: 'the device signs header.payload');

      await auth.attestOnLaunch(now: day0.add(const Duration(days: 5)));
      expect((client.devicesAttested, signed.length), (2, 1),
          reason: 'registered once; the JWT kept while 2 days are left');
      await auth.attestOnLaunch(
          now: day0.add(const Duration(days: 6, hours: 1)));
      expect((client.devicesAttested, signed.length), (2, 2),
          reason: 'under a day left: a new one, same key');
      expect(client.attestationJwt, isNot(jwt));

      // a restart picks the JWT up before anything is sent
      final restarted = _FakeAuthClient();
      final again = AuthService(client: restarted, storage: storage);
      await again.init();
      expect(restarted.attestationJwt, client.attestationJwt);
      expect(auth.currentUserId, 'c9d8e7f65', reason: 'never signed out');
      expect(client.calls.where((c) => c == 'send'), isEmpty,
          reason: 'no new code asked for');
      await auth.dispose();
      await again.dispose();
    });

    test('discoverability: chosen numbers go hashed, stay on this phone, '
        'and go at logout (decision 223)', () async {
      final storage = _InMemoryStorage(initial: {
        'v3.accesskey': 'sk_live',
        'v3.user_id': 'c9d8e7f65',
      });
      final client = _FakeAuthClient();
      final auth = AuthService(client: client, storage: storage);
      await auth.init();
      expect(auth.discoverability, Discoverability.everyone,
          reason: 'an account that never chose is found by everyone');

      await auth.setDiscoverability(Discoverability.chosen,
          chosen: ['+919876543210', '+919876543211', '+919876543210']);
      // SHA-256 of each E.164 number, like a contact lookup, once each
      String hash(String p) => sha256.convert(utf8.encode(p)).toString();
      expect(client.discoverability, [
        'chosen',
        [hash('+919876543210'), hash('+919876543211')],
      ]);
      expect(auth.chosenPhones, hasLength(3));
      // Leaving `chosen` keeps this phone's copy of the list for next time.
      await auth.setDiscoverability(Discoverability.nobody);
      expect(client.discoverability, ['nobody', null]);
      expect(auth.chosenPhones, hasLength(3));

      final restarted = _FakeAuthClient();
      final again = AuthService(client: restarted, storage: storage);
      await again.init();
      expect(restarted.attestationJwt, client.attestationJwt);
      expect(again.discoverability, Discoverability.nobody);
      expect(again.chosenPhones,
          ['+919876543210', '+919876543211', '+919876543210']);

      client.profileDiscoverability = 'chosen';
      expect(await auth.refreshDiscoverability(), Discoverability.chosen);
      client.profileThrows = true;
      expect(await auth.refreshDiscoverability(), Discoverability.chosen,
          reason: 'offline keeps the last known');

      await auth.logout();
      expect(auth.discoverability, Discoverability.everyone);
      expect(auth.chosenPhones, isEmpty);
      expect(await storage.read(key: 'v3.chosenPhones'), isNull);
      await auth.dispose();
      await again.dispose();
    });

    test('logout clears secure storage, AuthClient, and emits false', () async {
      final storage = _InMemoryStorage(
        initial: {
          'v3.accesskey': 'sk_live',
          'v3.user_id': 'c9d8e7f65',
        },
      );
      final client = _FakeAuthClient();
      final auth = AuthService(client: client, storage: storage);
      await auth.init();
      expect(auth.isLoggedIn, isTrue);

      final emissions = <bool>[];
      final sub = auth.authStateChange.listen(emissions.add);

      await auth.logout();

      expect(client.revokeCallCount, 1);
      expect(auth.isLoggedIn, isFalse);
      expect(client.currentAccesskey, isNull);
      expect(await storage.read(key: 'v3.accesskey'), isNull);
      expect(await storage.read(key: 'v3.user_id'), isNull);

      await _pumpEventQueue();
      expect(emissions, [false]);

      await sub.cancel();
      await auth.dispose();
    });

    test('logout proceeds locally even if revokeSession throws', () async {
      final storage = _InMemoryStorage(
        initial: {
          'v3.accesskey': 'sk_live',
          'v3.user_id': 'deadbeef1',
        },
      );
      final client = _FakeAuthClient()..revokeThrows = true;
      final auth = AuthService(client: client, storage: storage);
      await auth.init();
      expect(auth.isLoggedIn, isTrue);

      // Must not throw — offline logout is still a valid user intent.
      await auth.logout();

      expect(auth.isLoggedIn, isFalse);
      expect(await storage.read(key: 'v3.accesskey'), isNull);

      await auth.dispose();
    });

    test('login opens the account store, logout keeps it, delete erases it',
        () async {
      final client = _FakeAuthClient()
        ..verifyResult = const OtpVerifyResult(
          accesskey: 'sk_fresh_xyz',
          refreshToken: 'rt_xyz',
          userId: 'b7c1d2e3f',
          accesskeyTtl: Duration(days: 30),
          refreshTokenTtl: Duration(days: 90),
          isNewUser: false,
        );
      const keyName = 'v3.e2ee.wrappingKey.b7c1d2e3f';
      final storage = _InMemoryStorage(initial: {
        'v3.otpSessionId': 'otp',
        keyName: 'account wrapping key',
        'v3.e2ee.wrappingKey.other': 'another account key',
      });
      final auth = AuthService(
        client: client,
        storage: storage,
      );
      await auth.init();
      final calls = <String>[];
      auth.onLogin = (userId) async {
        expect(await storage.read(key: 'v3.accesskey'), isNull,
            reason:
                'a background engine must not restore before the DB exists');
        calls.add('open $userId');
      };
      auth.onLogout = ({bool erase = false}) async =>
          calls.add(erase ? 'close+erase' : 'close');

      await auth.verifyOtp('+911234567890', '123456');
      await auth.logout();
      expect(await storage.read(key: keyName), 'account wrapping key');
      client.restoreSession(accesskey: 'sk_live', userId: 'b7c1d2e3f');
      await auth.deleteAccount('DELETE alice_k');

      expect(calls, ['open b7c1d2e3f', 'close', 'close+erase']);
      expect(await storage.read(key: keyName), isNull);
      expect(await storage.read(key: 'v3.e2ee.wrappingKey.other'),
          'another account key');
      await auth.dispose();
    });
  });
}

Future<void> _pumpEventQueue() async {
  await Future<void>.delayed(const Duration(milliseconds: 5));
}

/// In-memory FlutterSecureStorage stand-in. Implements just the
/// methods AuthService touches; everything else throws.
class _InMemoryStorage implements FlutterSecureStorage {
  final Map<String, String> _data;

  _InMemoryStorage({Map<String, String>? initial}) : _data = {...?initial};

  int reads = 0;

  /// Set when one of the values cannot be read.
  bool readAllFails = false;

  @override
  Future<Map<String, String>> readAll({
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    reads++;
    if (readAllFails) throw StateError('unreadable');
    return {..._data};
  }

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    reads++;
    return _data[key];
  }

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (value == null) {
      _data.remove(key);
    } else {
      _data[key] = value;
    }
  }

  @override
  Future<void> delete({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    _data.remove(key);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    throw UnsupportedError(
      '_InMemoryStorage.${invocation.memberName} — not implemented for tests',
    );
  }
}

/// Subclass of the real [AuthClient] that overrides the method bodies
/// AuthService actually calls (`verifyOtp`, `revokeSession`) with
/// in-memory fakes. The genuine `AuthClient.restoreSession` /
/// `clearSession` / `currentAccesskey` / `currentUserId` paths remain
/// live so we're exercising the real in-memory session state machine.
class _FakeAuthClient extends AuthClient {
  OtpVerifyResult? verifyResult;
  bool revokeThrows = false;
  int revokeCallCount = 0;
  final List<String> calls = [];
  int? resendStatus;
  int _sessions = 0;

  /// What otpChallenge answers; null = an older server without it (404).
  String? challenge;

  /// The attestation of each sendOtp, in order.
  final List<Map<String, Object?>?> attestations = [];

  /// attestDevice calls; [attestDeviceThrows] answers like an older server.
  int devicesAttested = 0;
  bool attestDeviceThrows = false;

  @override
  Future<String> attestDevice(Map<String, Object?> attestation) async {
    devicesAttested++;
    if (attestDeviceThrows) {
      throw AuthClientException('attestDevice', 404, 'NOT_FOUND', null);
    }
    return 'kid-$devicesAttested';
  }

  @override
  Future<String> otpChallenge() async =>
      challenge ??
      (throw AuthClientException('otpChallenge', 404, 'NOT_FOUND', null));

  _FakeAuthClient() : super(baseUrl: Uri.parse('https://example.invalid'));

  /// The last setDiscoverability: [mode, phoneHashes].
  List<Object?>? discoverability;
  String profileDiscoverability = 'everyone';
  bool profileThrows = false;

  @override
  Future<void> setDiscoverability(String mode,
      {List<String>? phoneHashes}) async {
    discoverability = [mode, phoneHashes];
  }

  @override
  Future<Map<String, dynamic>> getOwnProfile() async {
    if (profileThrows) throw StateError('offline');
    return {'discoverability': profileDiscoverability};
  }

  @override
  Future<OtpVerifyResult> verifyOtp({
    required String phone,
    required String code,
    required String sessionId,
  }) async {
    final r = verifyResult;
    if (r == null) {
      throw StateError('verifyResult not configured');
    }
    // Mirror the production behaviour: a successful verifyOtp seeds
    // the in-memory session so transports can read it immediately.
    restoreSession(
      accesskey: r.accesskey,
      userId: r.userId,
      refreshToken: r.refreshToken,
    );
    return r;
  }

  @override
  Future<OtpSendResult> sendOtp({
    required String phone,
    Map<String, Object?>? attestation,
  }) async {
    calls.add('send');
    attestations.add(attestation);
    _sessions += 1;
    return OtpSendResult(
      sessionId: 'otp-$_sessions',
      retryAfter: const Duration(seconds: 30),
      expiresIn: const Duration(minutes: 10),
    );
  }

  @override
  Future<OtpSendResult> resendOtp({
    required String sessionId,
    required String phone,
  }) async {
    calls.add('resend $sessionId $phone');
    final status = resendStatus;
    if (status != null) {
      throw AuthClientException('resendOtp', status, 'SESSION_EXPIRED', null);
    }
    return OtpSendResult(
      sessionId: sessionId,
      retryAfter: const Duration(seconds: 30),
      expiresIn: const Duration(minutes: 9),
    );
  }

  @override
  Future<void> revokeSession() async {
    revokeCallCount += 1;
    if (revokeThrows) {
      throw StateError('simulated revoke network error');
    }
  }

  @override
  Future<void> deleteAccount({required String confirmation}) async {}
}
