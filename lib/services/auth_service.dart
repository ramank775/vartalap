/// v3 auth adapter — wraps [AuthClient] and persists the session
/// (accesskey + user_id + refreshToken + deviceId) in
/// flutter_secure_storage.
///
/// Surface per V3_ARCHITECTURE.md decision 7 and AUTH_CONTRACT.md
/// §3 (OTP), §4 (sessions), §8 (logout).
library vartalap.services.auth_service;

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:vartalap_transport/vartalap_transport.dart';

import 'package:vartalap_crypto/vartalap_crypto.dart';
import 'e2ee_account.dart';

/// Secure-storage keys per AUTH_CONTRACT §14.1.
const String _keyAccesskey = 'v3.accesskey';
const String _keyUserId = 'v3.user_id';
const String _keyRefreshToken = 'v3.refreshToken';
const String _keyDeviceId = 'v3.deviceId';
const String _keyOtpSessionId = 'v3.otpSessionId';
const String _keyOtpPhone = 'v3.otpPhone';
const String _keyPhone = 'v3.phone';
const String _keyDisplayName = 'v3.displayName';
const String _keyUsername = 'v3.username';
const String _keyStatusText = 'v3.statusText';
const String _keyUsernameKey = 'v3.usernameKey';
const String _keyDiscoverability = 'v3.discoverability';
const String _keyChosenPhones = 'v3.chosenPhones';

/// Decision 297: the `kid` the server registered this sign-in's
/// attestation key under, and the latest attestation JWT.
const String _keyAttestKid = 'v3.attestKid';
const String _keyAttestJwt = 'v3.attestJwt';

/// How long a device attestation JWT is good for (the server allows at
/// most its --attestation-jwt-days, 7).
const Duration kAttestationJwtLife = Duration(days: 7);

const _sessionKeys = [
  _keyAttestKid,
  _keyAttestJwt,
  _keyDiscoverability,
  _keyChosenPhones,
  _keyAccesskey,
  _keyUserId,
  _keyRefreshToken,
  _keyPhone,
  _keyDisplayName,
  _keyUsername,
  _keyUsernameKey,
  _keyStatusText,
  _keyOtpSessionId,
  _keyOtpPhone,
];

/// Decision 223: who may find this account by its phone number. Finding
/// someone by @username is never affected.
enum Discoverability {
  /// Anyone who has the number.
  everyone,

  /// Only the numbers on [AuthService.chosenPhones].
  chosen,

  /// Nobody: by @username only.
  nobody,
}

/// The server's `chosen` list limit.
const int kChosenPhonesMax = 500;

/// Decision 278: an Android Key Attestation chain (leaf first) whose
/// leaf certifies [challenge] (KeyAttestation.kt).
Future<List<Uint8List>> _keyAttestation(Uint8List challenge) async =>
    (await const MethodChannel('vartalap/attest')
        .invokeListMethod<Uint8List>('chain', challenge))!;

/// Decision 297: the lasting attestation key made anew over [challenge];
/// its chain, leaf first.
Future<List<Uint8List>> _attestationJwtKey(Uint8List challenge) async =>
    (await const MethodChannel('vartalap/attest')
        .invokeListMethod<Uint8List>('jwtKey', challenge))!;

/// Decision 297: [data] signed by that key, ES256 (r || s).
Future<Uint8List> _attestationJwtSign(Uint8List data) async =>
    (await const MethodChannel('vartalap/attest')
        .invokeMethod<Uint8List>('jwtSign', data))!;

class AuthService {
  final AuthClient _client;
  final FlutterSecureStorage _storage;
  final Future<List<Uint8List>> Function(Uint8List challenge) _attest;
  final Future<List<Uint8List>> Function(Uint8List challenge) _jwtKey;
  final Future<Uint8List> Function(Uint8List data) _jwtSign;

  /// Emits [true] after a successful [verifyOtp]; emits [false] after
  /// [logout]. Consumed by `main.dart` to route between login and the
  /// chat list.
  final StreamController<bool> _authState =
      StreamController<bool>.broadcast();

  String? _phoneNumber;
  String? _displayName;
  String? _username;

  /// AUTH_CONTRACT §4.5 optional 4-digit discovery key. The server
  /// stores it hashed and never echoes it, so this device-local copy is
  /// the only place the plaintext lives — it is what the profile row
  /// renders.
  String? _usernameKey;
  String? _statusText;
  Discoverability? _discoverability;

  /// The `chosen` list as E.164 numbers. The server keeps it only as
  /// tokens it cannot read back, so this phone's copy is the only one;
  /// kept when the mode changes, so picking `chosen` again starts from it.
  List<String> _chosenPhones = const [];
  final StreamController<String?> _displayNameChange =
      StreamController<String?>.broadcast();
  final StreamController<String?> _usernameChange =
      StreamController<String?>.broadcast();
  final StreamController<String?> _statusTextChange =
      StreamController<String?>.broadcast();

  /// Held between [sendOtp] and [verifyOtp] — the server's session
  /// identifier for the OTP attempt (AUTH_CONTRACT §3.1).
  String? _otpSessionId;

  /// Ran at the top of [logout], before the session is revoked — the
  /// push topic deregistration (AUTH_CONTRACT §5.1) needs the accesskey
  /// that revoke is about to invalidate. Set by `main.dart`; failures
  /// are swallowed so a dead hook can never trap a user in a session.
  Future<void> Function()? onBeforeLogout;

  /// Ran by [verifyOtp] before publishing the session to secure storage or
  /// [authStateChange]. The account DB must exist before another engine can
  /// restore that session.
  Future<void> Function(String userId)? onLogin;

  /// Ran by [logout] once the session is gone, before [authStateChange]
  /// emits false. `main.dart` closes the account's store and keeps its
  /// file for the next sign-in (AUTH_CONTRACT §8.4); [erase], from
  /// [deleteAccount], deletes the file too.
  Future<void> Function({bool erase})? onLogout;

  /// Set after a successful [verifyOtp] if the server returned a
  /// default channel (mock-server seed-peer feature). Consumed once
  /// by the post-login bootstrap in `main.dart`.
  String? lastDefaultChannelId;

  AuthService({
    required AuthClient client,
    FlutterSecureStorage? storage,
    Future<List<Uint8List>> Function(Uint8List challenge)? attest,
    Future<List<Uint8List>> Function(Uint8List challenge)? jwtKey,
    Future<Uint8List> Function(Uint8List data)? jwtSign,
  })  : _client = client,
        _attest = attest ?? _keyAttestation,
        _jwtKey = jwtKey ?? _attestationJwtKey,
        _jwtSign = jwtSign ?? _attestationJwtSign,
        _storage = storage ??
            const FlutterSecureStorage(
                aOptions: AndroidOptions(resetOnError: false));

  Future<E2eeRecordStore> openCryptoRecords(Database db, String userId) =>
      openAccountRecords(db, accountId: userId, storage: _storage);

  Future<void> resetCryptoRecords(Database db, String userId) =>
      resetAccountRecords(db, accountId: userId, storage: _storage);

  /// Observable auth state. True after login, false after logout.
  /// Does NOT emit the current value on subscribe — callers read
  /// [isLoggedIn] synchronously before subscribing.
  Stream<bool> get authStateChange => _authState.stream;

  /// Rehydrates the in-memory session from secure storage. Call once
  /// at app boot, BEFORE wiring transports (they read
  /// `AuthClient.currentAccesskey` on their first frame).
  ///
  /// Also ensures a stable deviceId exists (generated on first boot,
  /// persisted forever).
  Future<void> init({
    Future<bool> Function(String userId)? hasAccountDatabase,
  }) async {
    // Apple Keychain can outlive an uninstall; a missing local account must
    // sign in and enroll fresh before any old session can pull messages.
    final saved = await _readSaved();
    final storedUser = saved[_keyUserId];
    if (storedUser != null &&
        hasAccountDatabase != null &&
        !await hasAccountDatabase(storedUser)) {
      await _clearStoredSession();
      saved.removeWhere((key, _) => _sessionKeys.contains(key));
    }
    // Ensure deviceId exists.
    var deviceId = saved[_keyDeviceId];
    if (deviceId == null) {
      deviceId = _generateDeviceId();
      await _storage.write(key: _keyDeviceId, value: deviceId);
    }
    _client.setDeviceId(deviceId);

    // Restore session if we have one.
    final accesskey = saved[_keyAccesskey];
    final userId = saved[_keyUserId];
    final refreshToken = saved[_keyRefreshToken];
    if (accesskey != null && userId != null) {
      _client.restoreSession(
        accesskey: accesskey,
        userId: userId,
        refreshToken: refreshToken,
        deviceId: deviceId,
      );
      _client.attestationJwt = saved[_keyAttestJwt];
    }

    // Restore in-flight OTP session (survives hot restart).
    _otpSessionId = saved[_keyOtpSessionId];
    // Prefer the permanent phone (set on verifyOtp); fall back to the
    // OTP scratch key so a hot restart mid-OTP still shows the number.
    _phoneNumber = saved[_keyPhone] ?? saved[_keyOtpPhone];
    _displayName = saved[_keyDisplayName];
    _username = saved[_keyUsername];
    _usernameKey = saved[_keyUsernameKey];
    _statusText = saved[_keyStatusText];
    _discoverability =
        Discoverability.values.asNameMap()[saved[_keyDiscoverability]];
    final chosen = saved[_keyChosenPhones];
    _chosenPhones =
        chosen == null ? const [] : (jsonDecode(chosen) as List).cast<String>();
  }

  /// Everything saved, in one call: the plugin unlocks its key in Android's
  /// Keystore again for every call, about 16 ms each on a Pixel 10, and one
  /// by one that was 250 ms of every start.
  Future<Map<String, String>> _readSaved() async {
    try {
      return {...await _storage.readAll()};
    } catch (_) {
      // one value that cannot be read fails them all, and it may be
      // somebody else's: ours one by one, then
      return {
        for (final key in [_keyDeviceId, ..._sessionKeys])
          if (await _storage.read(key: key) case final value?) key: value,
      };
    }
  }

  /// True iff the [AuthClient] has an in-memory session. Synchronous —
  /// post-[init] state.
  bool get isLoggedIn => _client.currentAccesskey != null;

  /// The logged-in user's `user_id`, if any. Display names resolve to
  /// contact rows (AUTH_CONTRACT §2.4) — this is the wire identifier.
  String? get currentUserId => _client.currentUserId;

  /// Last phone number we attempted OTP against. Used by the
  /// verify-OTP screen so it can show "6-digit code sent to +91…".
  String? get phoneNumber => _phoneNumber;

  /// User-chosen display name. Local-only for now (no server endpoint
  /// in v3.0); persisted in secure storage and emitted on
  /// [displayNameChange] when set or cleared.
  String? get displayName => _displayName;

  /// Emits the new value (or null) whenever [setDisplayName] is called.
  Stream<String?> get displayNameChange => _displayNameChange.stream;

  /// Persist [name] (trimmed) as the user's display name. Pass null or
  /// empty to clear. Best-effort PATCH to `/v3.0/users/me` so peers
  /// sharing a channel get a `ProfileEdited` push and update their
  /// local contact row. Server failures are swallowed — local-first
  /// wins, and the next successful patch covers the drift.
  Future<void> setDisplayName(String? name) async {
    final trimmed = name?.trim();
    if (trimmed == null || trimmed.isEmpty) {
      _displayName = null;
      await _storage.delete(key: _keyDisplayName);
    } else {
      _displayName = trimmed;
      await _storage.write(key: _keyDisplayName, value: trimmed);
    }
    _displayNameChange.add(_displayName);
    if (isLoggedIn) {
      try {
        await _client.patchOwnProfile(displayName: (value: _displayName));
      } catch (_) {/* offline / 5xx → local-only */}
    }
  }

  String? get username => _username;

  /// Our name on "Message yourself" (New chat, Forward to…).
  String get selfName =>
      _displayName ?? (_username == null ? 'You' : '@$_username');

  Stream<String?> get usernameChange => _usernameChange.stream;

  /// Best-effort uniqueness check against
  /// `POST /v3.0/users/username/check`. The profile screen calls this
  /// debounced while the user types; the result drives the inline
  /// availability indicator. Server is the source of truth — the
  /// final `PATCH` may still 409 on a race, which we surface back
  /// through the same UI as a "taken" reason.
  Future<UsernameAvailability> checkUsernameAvailability(
      String candidate) async {
    if (!isLoggedIn) {
      return const UsernameAvailability(available: true);
    }
    try {
      return await _client.checkUsername(candidate);
    } catch (_) {
      // Network blip or 5xx — treat as inconclusive (don't block save).
      return const UsernameAvailability(available: true);
    }
  }

  /// Set (or, with null/empty, clear) the username.
  ///
  /// Unlike the other profile setters this one is NOT local-first: the
  /// username is the account's public identity and the server owns
  /// uniqueness, so a rejected PATCH must not leave the device
  /// believing it holds a handle it does not. The server write happens
  /// first and throws on failure; local state only moves after it
  /// lands.
  Future<void> setUsername(String? value) async {
    final trimmed = value?.trim();
    final next = (trimmed == null || trimmed.isEmpty) ? null : trimmed;
    if (isLoggedIn) {
      await _client.patchOwnProfile(username: (value: next));
    }
    _username = next;
    if (next == null) {
      await _storage.delete(key: _keyUsername);
      // §4.5: clearing the handle clears the key server-side too.
      _usernameKey = null;
      await _storage.delete(key: _keyUsernameKey);
    } else {
      await _storage.write(key: _keyUsername, value: next);
    }
    _usernameChange.add(_username);
  }

  /// This phone's copy of the 4-digit username key. Null also means
  /// unknown after signing in on another phone. AUTH_CONTRACT §4.5.
  String? get usernameKey => _usernameKey;

  /// Set or clear the username key. Server-first for the same reason
  /// as [setUsername] — the server validates the 4-digit shape and the
  /// "only while a username is set" rule, and the value it stores is
  /// the one that actually gates §7.6 lookups.
  Future<void> setUsernameKey(String? value) async {
    final trimmed = value?.trim();
    final next = (trimmed == null || trimmed.isEmpty) ? null : trimmed;
    if (isLoggedIn) {
      await _client.patchOwnProfile(usernameKey: (value: next));
    }
    _usernameKey = next;
    if (next == null) {
      await _storage.delete(key: _keyUsernameKey);
    } else {
      await _storage.write(key: _keyUsernameKey, value: next);
    }
    _usernameChange.add(_username);
  }

  String? get statusText => _statusText;
  Stream<String?> get statusTextChange => _statusTextChange.stream;

  Future<void> setStatusText(String? value) async {
    final trimmed = value?.trim();
    if (trimmed == null || trimmed.isEmpty) {
      _statusText = null;
      await _storage.delete(key: _keyStatusText);
    } else {
      _statusText = trimmed;
      await _storage.write(key: _keyStatusText, value: trimmed);
    }
    _statusTextChange.add(_statusText);
    if (isLoggedIn) {
      try {
        await _client.patchOwnProfile(statusText: (value: _statusText));
      } catch (_) {/* offline / 5xx → local-only */}
    }
  }

  /// Last known; an account that never chose is [Discoverability.everyone].
  Discoverability get discoverability =>
      _discoverability ?? Discoverability.everyone;

  List<String> get chosenPhones => _chosenPhones;

  /// The server's value, which another phone of this account may have
  /// set. Offline, the last known one.
  Future<Discoverability> refreshDiscoverability() async {
    try {
      final mode = Discoverability.values
          .asNameMap()[(await _client.getOwnProfile())['discoverability']];
      if (mode != null) {
        _discoverability = mode;
        await _storage.write(key: _keyDiscoverability, value: mode.name);
      }
    } catch (_) {/* offline: keep the last known */}
    return discoverability;
  }

  /// `PUT /v3.0/users/me/discoverability`. [chosen] are E.164 numbers,
  /// sent hashed like a contact lookup; only `chosen` sends them. Throws
  /// when the server did not take it.
  Future<void> setDiscoverability(Discoverability mode,
      {List<String>? chosen}) async {
    final phones = chosen ?? _chosenPhones;
    await _client.setDiscoverability(mode.name,
        phoneHashes: mode == Discoverability.chosen
            ? {for (final p in phones) sha256.convert(utf8.encode(p)).toString()}
                .toList()
            : null);
    _discoverability = mode;
    await _storage.write(key: _keyDiscoverability, value: mode.name);
    if (chosen != null) {
      _chosenPhones = List.unmodifiable(chosen);
      await _storage.write(key: _keyChosenPhones, value: jsonEncode(chosen));
    }
  }

  /// Who sees this account's last seen and online: `everyone`,
  /// `contacts`, `nobody`, `only` or `except` (SYNC_PROTOCOL §22). The
  /// server keeps it and enforces it, so it is read from there; it is
  /// set through [ChatService.setPresence], which resolves labels.
  /// Throws when offline.
  Future<String> presenceSetting() async =>
      (await _client.getOwnProfile())['presence'] as String? ?? 'everyone';

  /// `POST /v3.0/auth/otp/send` — AUTH_CONTRACT §3.1.
  ///
  /// Returns the [OtpSendResult] containing the sessionId needed for
  /// [verifyOtp]. Also stashes the sessionId internally so the
  /// verify-OTP screen doesn't need to carry it.
  Future<OtpSendResult> sendOtp(String phone) async {
    _phoneNumber = phone;
    final result =
        await _client.sendOtp(phone: phone, attestation: await _attestation());
    _otpSessionId = result.sessionId;
    await _storage.write(key: _keyOtpSessionId, value: result.sessionId);
    await _storage.write(key: _keyOtpPhone, value: phone);
    return result;
  }

  /// Decision 278: proof that a real phone asks for the code, or null
  /// (an older server, no hardware attestation, too slow). The server
  /// sends without it too, from a small shared budget, so sign-in never
  /// waits on it.
  Future<Map<String, Object?>?> _attestation() async {
    try {
      return await () async {
        final challenge = await _client.otpChallenge();
        final chain =
            await _attest(base64Url.decode(base64Url.normalize(challenge)));
        return {
          'challenge': challenge,
          'chain': [for (final cert in chain) base64.encode(cert)],
        };
      }()
          .timeout(const Duration(seconds: 10));
    } catch (_) {
      return null;
    }
  }

  /// Decision 297: this device's attestation JWT, made and signed here
  /// with a hardware key the server registered once per sign-in (decision
  /// 296's attestation, which also covers phones signed in before
  /// attestation). Called at every app start and after a sign-in, in the
  /// background: never a sign-out, never a wait. Registers the key when
  /// this sign-in has none yet, and makes a new JWT when the last has
  /// under a day left; a failure (an older server, no hardware
  /// attestation, offline) waits for the next start.
  Future<void> attestOnLaunch({DateTime? now}) async {
    final userId = _client.currentUserId;
    final deviceId = await _storage.read(key: _keyDeviceId);
    if (_client.currentAccesskey == null ||
        userId == null ||
        deviceId == null) {
      return;
    }
    final at = now ?? DateTime.now();
    var kid = await _storage.read(key: _keyAttestKid);
    if (kid == null) {
      try {
        kid = await () async {
          final challenge = await _client.otpChallenge();
          final chain = await _jwtKey(
              base64Url.decode(base64Url.normalize(challenge)));
          return _client.attestDevice({
            'challenge': challenge,
            'chain': [for (final cert in chain) base64.encode(cert)],
          });
        }()
            .timeout(const Duration(seconds: 20));
      } catch (_) {
        return; // again at the next start
      }
      await _storage.write(key: _keyAttestKid, value: kid);
      await _storage.delete(key: _keyAttestJwt);
    }
    final held = await _storage.read(key: _keyAttestJwt);
    if (held != null &&
        _jwtExpiry(held).difference(at) > const Duration(days: 1)) {
      _client.attestationJwt = held;
      return;
    }
    try {
      final jwt = await _makeJwt(kid, userId, deviceId, at);
      await _storage.write(key: _keyAttestJwt, value: jwt);
      _client.attestationJwt = jwt;
    } catch (_) {
      // the key is gone (a restored backup): register a new one next start
      await _storage.delete(key: _keyAttestKid);
    }
  }

  Future<String> _makeJwt(
      String kid, String userId, String deviceId, DateTime at) async {
    String part(Map<String, Object?> json) =>
        base64Url.encode(utf8.encode(jsonEncode(json))).replaceAll('=', '');
    final iat = at.millisecondsSinceEpoch ~/ 1000;
    final input = '${part({'alg': 'ES256', 'typ': 'JWT', 'kid': kid})}.'
        '${part({
          'sub': userId,
          'did': deviceId,
          'iat': iat,
          'exp': iat + kAttestationJwtLife.inSeconds,
        })}';
    final sig = await _jwtSign(Uint8List.fromList(utf8.encode(input)));
    return '$input.${base64Url.encode(sig).replaceAll('=', '')}';
  }

  static DateTime _jwtExpiry(String jwt) {
    try {
      final claims = jsonDecode(utf8.decode(
              base64Url.decode(base64Url.normalize(jwt.split('.')[1]))))
          as Map<String, dynamic>;
      return DateTime.fromMillisecondsSinceEpoch((claims['exp'] as int) * 1000);
    } catch (_) {
      return DateTime.fromMillisecondsSinceEpoch(0);
    }
  }

  /// Resend on the OTP screen: the same session (§3.3), so the wrong-code
  /// count carries forward instead of resetting with a new session. One
  /// that is gone, expired or locked starts over with [sendOtp].
  Future<OtpSendResult> resendOtp(String phone) async {
    final sessionId = _otpSessionId;
    if (sessionId == null) return sendOtp(phone);
    try {
      return await _client.resendOtp(sessionId: sessionId, phone: phone);
    } on AuthClientException catch (e) {
      if (const {404, 410, 423}.contains(e.statusCode)) return sendOtp(phone);
      rethrow;
    }
  }

  /// `POST /v3.0/auth/otp/verify` — AUTH_CONTRACT §3.2.
  ///
  /// On success:
  /// 1. [AuthClient] receives the in-memory session; [onLogin] opens its DB.
  /// 2. Persist user_id + refreshToken, then accesskey, to secure storage.
  /// 3. Emit `true` on [authStateChange] so `main.dart` swaps the
  ///    root widget from login to chat list.
  ///
  /// On throw: no persistence, no state emit. Caller shows the error
  /// and the user re-enters the OTP.
  Future<OtpVerifyResult> verifyOtp(String phone, String code) async {
    final sessionId = _otpSessionId;
    if (sessionId == null) {
      throw StateError('verifyOtp called before sendOtp');
    }
    final result = await _client.verifyOtp(
      phone: phone,
      code: code,
      sessionId: sessionId,
    );
    _otpSessionId = null;
    _phoneNumber = phone;
    // AUTH_CONTRACT §2.4: null here (always so for a fresh signup, and
    // possible for a returning account) is exactly the signal that the
    // mandatory "choose username" screen must come next.
    _username = result.username;
    if (_username == null) {
      await _storage.delete(key: _keyUsername);
    } else {
      await _storage.write(key: _keyUsername, value: _username);
    }
    _usernameChange.add(_username);
    lastDefaultChannelId = result.defaultChannelId;
    await _storage.delete(key: _keyOtpSessionId);
    await _storage.delete(key: _keyOtpPhone);
    // a new session: its attestation key is registered afresh (297)
    await _storage.delete(key: _keyAttestKid);
    await _storage.delete(key: _keyAttestJwt);
    try {
      await onLogin?.call(result.userId);
      await _storage.write(key: _keyUserId, value: result.userId);
      await _storage.write(key: _keyRefreshToken, value: result.refreshToken);
      await _storage.write(key: _keyPhone, value: phone);
      await _storage.write(key: _keyAccesskey, value: result.accesskey);
    } catch (_) {
      _client.clearSession();
      await _clearStoredSession();
      await onLogout?.call(erase: false);
      rethrow;
    }
    _authState.add(true);
    return result;
  }

  /// Coalesce concurrent refresh attempts. Multiple callers (the
  /// scheduler observing AUTH_FAILURE, the WS observing
  /// WS_REAUTH_REQUIRED) can fire near-simultaneously; we share the
  /// same in-flight future so we only hit the server once.
  Future<bool>? _refreshInFlight;

  /// Try to refresh the session by exchanging the stored refresh token
  /// for a new accesskey. On success: persist the new tokens and
  /// return true. On failure (no token, refresh rejected): tear down
  /// the local session via [logout] and return false — that emits
  /// `authStateChange=false` so the UI routes to login.
  ///
  /// Coalesced — concurrent calls share one in-flight future, so two
  /// near-simultaneous AUTH_FAILUREs hit the server once.
  Future<bool> refreshSession() {
    final existing = _refreshInFlight;
    if (existing != null) return existing;
    final fut = _doRefresh().whenComplete(() => _refreshInFlight = null);
    _refreshInFlight = fut;
    return fut;
  }

  Future<bool> _doRefresh() async {
    final newKey = await _client.refresh();
    debugPrint('Auth: session refresh ${newKey == null ? 'failed' : 'done'}');
    if (newKey == null) {
      // Refresh failed — refresh token is gone or rejected. Force the
      // user back to login by tearing down the session.
      await logout();
      return false;
    }
    // Persist the freshened tokens. AuthClient.refresh updated its
    // in-memory state but not the storage layer.
    await _storage.write(key: _keyAccesskey, value: newKey);
    final newRt = _client.currentRefreshToken;
    if (newRt != null) {
      await _storage.write(key: _keyRefreshToken, value: newRt);
    }
    return true;
  }

  /// `POST /v3.0/users/me/delete` — AUTH_CONTRACT §8.2. [confirmation]
  /// is what the user typed ("DELETE <username>"); the server checks it.
  /// Then this device signs out like [logout], whose server calls are
  /// best effort, so the now-dead session doesn't stop the teardown,
  /// and the account's local store is erased.
  Future<void> deleteAccount(String confirmation) async {
    await _client.deleteAccount(confirmation: confirmation);
    await _logout(erase: true);
  }

  /// `POST /v3.0/auth/session/revoke` — AUTH_CONTRACT §4.6.
  ///
  /// Order matters: we attempt the server revoke first so the server
  /// marks the accesskey invalid before we drop it locally. If the
  /// revoke throws (network down, server 5xx), we still clear local
  /// state — offline logout would otherwise trap the user in a broken
  /// session. The stale accesskey on the server will expire via its
  /// 30-day TTL.
  ///
  /// The account's local store is closed, not wiped ([onLogout]).
  Future<void> logout() => _logout();

  Future<void> _logout({bool erase = false}) async {
    debugPrint('Auth: signed out${erase ? ', account deleted' : ''}');
    final userId = currentUserId;
    try {
      await onBeforeLogout?.call();
    } catch (_) {
      // best effort — a failed deregistration must not block logout
    }
    try {
      await _client.revokeSession();
    } catch (_) {
      // best effort — fall through to local teardown
    }
    await _clearStoredSession();
    _client.clearSession();
    await onLogout?.call(erase: erase);
    if (erase && userId != null) {
      await deleteAccountRecordsKey(userId, _storage);
    }
    _phoneNumber = null;
    _displayName = null;
    _username = null;
    _usernameKey = null;
    _statusText = null;
    _discoverability = null;
    _chosenPhones = const [];
    _otpSessionId = null;
    _authState.add(false);
  }

  Future<void> _clearStoredSession() async {
    for (final key in _sessionKeys) {
      await _storage.delete(key: key);
    }
  }

  /// Disposes the internal state stream. Call on app exit.
  Future<void> dispose() async {
    await _authState.close();
    await _displayNameChange.close();
    await _usernameChange.close();
    await _statusTextChange.close();
  }

  /// Generate a stable device identifier (UUIDv4 — good enough for a
  /// random opaque token per AUTH_CONTRACT §3.1). We use v4 here
  /// because the deviceId doesn't need time-ordering — it just needs
  /// to be unique per install.
  static String _generateDeviceId() {
    final rng = Random.secure();
    final bytes = List<int>.generate(16, (_) => rng.nextInt(256));
    // Set version 4 (bits 6-7 of byte 6).
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    // Set variant 1 (bits 6-7 of byte 8).
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
        '${hex.substring(12, 16)}-${hex.substring(16, 20)}-'
        '${hex.substring(20)}';
  }
}
