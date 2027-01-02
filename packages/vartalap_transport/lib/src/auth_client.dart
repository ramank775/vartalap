import 'dart:async';
import 'dart:convert';
import 'dart:io' show HttpDate;

import 'package:http/http.dart' as http;

import 'auth_token_provider.dart';
import 'device_keys.dart';

/// Self-hosted OTP auth + session management per AUTH_CONTRACT.md.
///
/// Synchronous REST calls — these do NOT go through `outbound_ops`
/// (SPIKE_B_SYNC.md §12a lists them as "NOT in the queue"). They block
/// on the network and surface failures directly to the UI.
///
/// **Surface lock (2026-04-15).** Method signatures here are the
/// contract that step 8 (transports) and step 10 (UI) build against
/// in parallel. Adding methods is fine; changing existing signatures
/// requires deliberate cross-track coordination — the scheduler,
/// transport adapters, and UI all assume these shapes.
class AuthClient implements AuthTokenProvider {
  final Uri baseUrl;
  final http.Client _client;

  /// Shared with the asset client, so its API calls carry the build too.
  http.Client get httpClient => _client;
  final bool _ownsClient;

  String? _accesskey;
  String? _userId;
  String? _refreshToken;
  String? _deviceId;

  /// Server time of this process's last sign-in: the otp/verify
  /// response's `Date` header, null without a usable one. Seeds a fresh
  /// account's pull pointer (`freshSyncPointer` in main.dart).
  DateTime? get signedInAt => _signedInAt;
  DateTime? _signedInAt;

  AuthClient({
    required this.baseUrl,
    http.Client? httpClient,
  })  : _client = httpClient ?? http.Client(),
        _ownsClient = httpClient == null;

  /// Seed in-memory session from persisted secure-storage values on app
  /// boot. UI calls this once at startup if the user has a saved
  /// session. Triggers no network. The transport adapters can call
  /// [refresh] later if the accesskey is rejected.
  void restoreSession({
    required String accesskey,
    required String userId,
    String? refreshToken,
    String? deviceId,
  }) {
    _accesskey = accesskey;
    _userId = userId;
    _refreshToken = refreshToken;
    _deviceId = deviceId;
  }

  /// Set the stable device identifier. Called once on boot from
  /// AuthService after reading (or generating) the persisted deviceId.
  void setDeviceId(String deviceId) {
    _deviceId = deviceId;
  }

  /// This installation's stable id; the server stamps it as
  /// `sender_device_id` and keys this phone's E2EE keys by it.
  String? get deviceId => _deviceId;

  /// Drops in-memory session state. Caller is responsible for clearing
  /// `flutter_secure_storage` and the local store.
  void clearSession() {
    attestationJwt = null;
    _accesskey = null;
    _userId = null;
    _refreshToken = null;
    _signedInAt = null;
  }

  /// Close the underlying HTTP client if we own it.
  void dispose() {
    if (_ownsClient) _client.close();
  }

  // ---- AuthTokenProvider ------------------------------------------------

  @override
  String? get currentAccesskey => _accesskey;

  @override
  String? get currentUserId => _userId;

  @override
  String? attestationJwt;

  /// Current in-memory refresh token. Exposed so the persistence layer
  /// (`AuthService`) can write it back to secure storage after
  /// [refresh] rotates it — the server may issue a new RT on every
  /// refresh.
  String? get currentRefreshToken => _refreshToken;

  @override
  Future<String?> refresh() async {
    final rt = _refreshToken;
    final did = _deviceId;
    if (rt == null || did == null) return null;
    try {
      final result = await refreshSession(refreshToken: rt, deviceId: did);
      _accesskey = result.accesskey;
      _refreshToken = result.refreshToken;
      _userId = result.userId;
      return result.accesskey;
    } catch (_) {
      return null;
    }
  }

  // ---- AUTH_CONTRACT endpoints -----------------------------------------

  /// `POST /v3.0/users/me/attestation` (decisions 296, 297): this
  /// signed-in device's lasting key, attested over an [otpChallenge]
  /// nonce; the `kid` its attestation JWTs name. 422 when it does not
  /// verify.
  Future<String> attestDevice(Map<String, Object?> attestation) async {
    final resp = await _client.post(
      baseUrl.resolve('/v3.0/users/me/attestation'),
      headers: _authHeaders(),
      body: jsonEncode(attestation),
    );
    _assertOk(resp, 'attestDevice');
    return (jsonDecode(resp.body) as Map<String, dynamic>)['kid'] as String;
  }

  /// `POST /v3.0/auth/otp/challenge` (decision 278): a single-use nonce,
  /// base64url, for the Key Attestation that goes with [sendOtp].
  Future<String> otpChallenge() async {
    final resp = await _post('/v3.0/auth/otp/challenge', body: {});
    _assertOk(resp, 'otpChallenge');
    return _decodeJson(resp)['challenge'] as String;
  }

  /// `POST /v3.0/auth/otp/send` — AUTH_CONTRACT §3.1. [attestation] is
  /// `{challenge, chain}` (decision 278); without it the server still
  /// sends, from a small shared budget.
  Future<OtpSendResult> sendOtp({
    required String phone,
    Map<String, Object?>? attestation,
  }) async {
    final did = _deviceId;
    if (did == null) {
      throw StateError('AuthClient.sendOtp: deviceId not set');
    }
    final resp = await _post('/v3.0/auth/otp/send', body: {
      'phone': phone,
      'deviceId': did,
      if (attestation != null) 'attestation': attestation,
    });
    _assertOk(resp, 'sendOtp');
    return OtpSendResult._fromJson(_decodeJson(resp));
  }

  /// `POST /v3.0/auth/otp/resend` — AUTH_CONTRACT §3.3: the same session,
  /// its wrong-code count carried forward. 404/410/423 when the session
  /// is gone, expired or locked; start over with [sendOtp] then. The
  /// server keeps no number to resend to (decision 223), so [phone] is
  /// the one the session was started for.
  Future<OtpSendResult> resendOtp({
    required String sessionId,
    required String phone,
  }) async {
    final resp = await _post('/v3.0/auth/otp/resend', body: {
      'sessionId': sessionId,
      'phone': phone,
    });
    _assertOk(resp, 'resendOtp');
    return OtpSendResult._fromJson(_decodeJson(resp));
  }

  /// `POST /v3.0/auth/otp/verify` — AUTH_CONTRACT §3.2.
  /// On success stores `accesskey` + `user_id` in memory; callers
  /// persist to `flutter_secure_storage`.
  Future<OtpVerifyResult> verifyOtp({
    required String phone,
    required String code,
    required String sessionId,
  }) async {
    final did = _deviceId;
    if (did == null) {
      throw StateError('AuthClient.verifyOtp: deviceId not set');
    }
    final resp = await _post('/v3.0/auth/otp/verify', body: {
      'sessionId': sessionId,
      'code': code,
      'deviceId': did,
    });
    _assertOk(resp, 'verifyOtp');
    final json = _decodeJson(resp);

    final accesskey = json['accesskey'] as String;
    final userId = json['user_id'] as String;
    final refreshToken = json['refreshToken'] as String;

    _accesskey = accesskey;
    _userId = userId;
    _refreshToken = refreshToken;
    final date = resp.headers['date'];
    try {
      _signedInAt = date == null ? null : HttpDate.parse(date);
    } catch (_) {
      _signedInAt = null;
    }

    return OtpVerifyResult(
      accesskey: accesskey,
      refreshToken: refreshToken,
      userId: userId,
      accesskeyTtl: Duration(
        milliseconds:
            (json['accesskeyExpiresAt'] as int) - DateTime.now().millisecondsSinceEpoch,
      ),
      refreshTokenTtl: Duration(
        milliseconds:
            (json['refreshTokenExpiresAt'] as int) - DateTime.now().millisecondsSinceEpoch,
      ),
      isNewUser: json['isNew'] as bool? ?? false,
      username: json['username'] as String?,
      defaultChannelId: json['defaultChannelId'] as String?,
    );
  }

  /// `POST /v3.0/auth/session/refresh` — AUTH_CONTRACT §4.3.
  Future<SessionRefreshResult> refreshSession({
    required String refreshToken,
    required String deviceId,
  }) async {
    final resp = await _post('/v3.0/auth/session/refresh', body: {
      'refreshToken': refreshToken,
      'deviceId': deviceId,
    });
    _assertOk(resp, 'refreshSession');
    final json = _decodeJson(resp);
    return SessionRefreshResult(
      userId: json['user_id'] as String,
      accesskey: json['accesskey'] as String,
      refreshToken: json['refreshToken'] as String,
      accesskeyExpiresAt: json['accesskeyExpiresAt'] as int,
      refreshTokenExpiresAt: json['refreshTokenExpiresAt'] as int,
    );
  }

  /// `POST /v3.0/auth/session/revoke` — AUTH_CONTRACT §4.6.
  Future<void> revokeSession() async {
    final headers = _authHeaders();
    final body = <String, dynamic>{};
    if (_refreshToken != null) {
      body['refreshToken'] = _refreshToken;
    }
    final resp = await _post('/v3.0/auth/session/revoke',
        body: body, headers: headers);
    // Best-effort: don't throw on failure — logout clears local state
    // regardless (AuthService handles this).
    if (resp.statusCode >= 200 && resp.statusCode < 300) return;
    // Surface server errors for logging but don't block logout.
    throw AuthClientException(
      'revokeSession',
      resp.statusCode,
      _tryParseErrorCode(resp),
      _tryParseErrorMessage(resp),
    );
  }

  /// `GET /v3.0/users/me` — AUTH_CONTRACT §4.4.
  Future<Map<String, dynamic>> getOwnProfile() async {
    final resp = await _get('/v3.0/users/me', headers: _authHeaders());
    _assertOk(resp, 'getOwnProfile');
    return _decodeJson(resp);
  }

  /// `PATCH /v3.0/users/me` — AUTH_CONTRACT §4.5.
  ///
  /// Each field is a `($PresentField, value)` tuple, the same tri-state
  /// shape `ChatStore.applyProfileEdit` uses: outer `null` = absent
  /// (leave unchanged), `(value: null)` = explicit JSON `null` (clear),
  /// `(value: 'x')` = set. A bare empty string is NOT "clear" — the
  /// contract reserves `null` for that.
  Future<Map<String, dynamic>> patchOwnProfile({
    ({String? value})? username,
    ({String? value})? usernameKey,
    ({String? value})? displayName,
    ({String? value})? avatarUrl,
    ({String? value})? statusText,
    String? presence,
    List<String>? presenceUsers,
  }) async {
    final body = <String, dynamic>{};
    // SYNC_PROTOCOL §22: who sees last seen and online, and whom `only` /
    // `except` names
    if (presence != null) body['presence'] = presence;
    if (presenceUsers != null) body['presenceUsers'] = presenceUsers;
    if (username != null) body['username'] = username.value;
    if (usernameKey != null) body['usernameKey'] = usernameKey.value;
    if (displayName != null) body['displayName'] = displayName.value;
    if (avatarUrl != null) body['avatarUrl'] = avatarUrl.value;
    if (statusText != null) body['statusText'] = statusText.value;

    final resp = await _patch('/v3.0/users/me',
        body: body, headers: _authHeaders());
    _assertOk(resp, 'patchOwnProfile');
    return _decodeJson(resp);
  }

  /// `PUT /v3.0/users/me/discoverability` — decision 223: who may find
  /// this account by phone number. [mode] is `everyone`, `chosen` or
  /// `nobody`; [phoneHashes] (SHA-256 hex of E.164 numbers, at most
  /// 500) is the whole `chosen` list, and only goes with `chosen`.
  Future<void> setDiscoverability(String mode,
      {List<String>? phoneHashes}) async {
    final resp = await _client.put(
        baseUrl.resolve('/v3.0/users/me/discoverability'),
        headers: _authHeaders(),
        body: jsonEncode({
          'mode': mode,
          if (mode == 'chosen') 'phoneHashes': phoneHashes ?? const [],
        }));
    _assertOk(resp, 'setDiscoverability');
  }

  /// `GET /v3.0/users/by-username/{username}` — AUTH_CONTRACT §7.6.
  ///
  /// Exact, case-insensitive match. Returns the public profile (no
  /// `phone`, §2.5). Throws [AuthClientException] with `statusCode 404`
  /// on a miss; when the target has a `usernameKey` set and [key] was
  /// omitted the mock answers 404 with `errorCode`
  /// `USERNAME_KEY_REQUIRED` so the picker knows to show the key field.
  /// A *wrong* key stays indistinguishable from a miss (§7.6).
  Future<Map<String, dynamic>> lookupByUsername(
    String username, {
    String? key,
  }) async {
    final path = '/v3.0/users/by-username/'
        '${Uri.encodeComponent(username.trim().toLowerCase())}'
        '${key == null || key.isEmpty ? '' : '?key=${Uri.encodeQueryComponent(key)}'}';
    final resp = await _get(path, headers: _authHeaders());
    _assertOk(resp, 'lookupByUsername');
    return _decodeJson(resp);
  }

  /// `POST /v3.0/users/username/check` — AUTH_CONTRACT §4.5.
  ///
  /// Pre-claim availability check the profile screen hits while the
  /// user is typing. Returns `(available: bool, reason: String?)`
  /// where `reason` is "taken" | "reserved" | "rate_limited" |
  /// "validation_failed" | null. The server is the source of truth;
  /// the client also runs a sync charset/length validator first to
  /// avoid burning the rate-limit on obviously-bad input.
  ///
  /// 404 from the server is treated as "endpoint not yet shipped" —
  /// we surface `available=true` so the UI doesn't block users on a
  /// missing endpoint while the server-side work is still pending.
  Future<UsernameAvailability> checkUsername(String username) async {
    final resp = await _post(
      '/v3.0/users/username/check',
      body: {'username': username},
      headers: _authHeaders(),
    );
    if (resp.statusCode == 404) {
      return const UsernameAvailability(available: true, reason: null);
    }
    _assertOk(resp, 'checkUsername');
    final json = _decodeJson(resp);
    return UsernameAvailability(
      available: json['available'] as bool? ?? false,
      reason: json['reason'] as String?,
    );
  }

  /// `GET /v3.0/users/<user_id>` — AUTH_CONTRACT §7.5.
  Future<Map<String, dynamic>> getUser(String userId) async {
    final resp =
        await _get('/v3.0/users/$userId', headers: _authHeaders());
    _assertOk(resp, 'getUser');
    return _decodeJson(resp);
  }

  /// `GET /v3.0/channels` — the caller's groups (SYNC_PROTOCOL §15.6).
  Future<List<Map<String, dynamic>>> getChannels() async {
    final resp = await _get('/v3.0/channels', headers: _authHeaders());
    _assertOk(resp, 'getChannels');
    return (jsonDecode(resp.body) as List).cast<Map<String, dynamic>>();
  }

  /// `GET /v3.0/channels/<channel_id>` — one group the caller is in;
  /// null when the server doesn't know it or the caller isn't in it.
  Future<Map<String, dynamic>?> getChannel(String channelId) async {
    final resp =
        await _get('/v3.0/channels/$channelId', headers: _authHeaders());
    if (resp.statusCode == 404 || resp.statusCode == 403) return null;
    _assertOk(resp, 'getChannel');
    return _decodeJson(resp);
  }

  // ---- invites, blocks, reports (SYNC_PROTOCOL §23) ---------------------

  /// `GET /v3.0/channels/connections`: connections, blocks and the pending
  /// invites the caller can see.
  Future<Map<String, dynamic>> getConnections() async {
    final resp =
        await _get('/v3.0/channels/connections', headers: _authHeaders());
    _assertOk(resp, 'getConnections');
    return _decodeJson(resp);
  }

  /// `POST /v3.0/channels/invites`: `sent`, or `connected` when they
  /// already are (or [userId] had invited us). 429 `invite_limit` past
  /// the cap.
  Future<String> sendInvite(String userId) async {
    final resp = await _post('/v3.0/channels/invites',
        body: {'user_id': userId}, headers: _authHeaders());
    _assertOk(resp, 'sendInvite');
    return _decodeJson(resp)['state'] as String;
  }

  /// `POST /v3.0/channels/{channel_id}/invite/accept`: a 1:1 invite
  /// answers `{state: connected}`, a group's the group as
  /// `GET /v3.0/channels/{id}` gives it.
  Future<Map<String, dynamic>> acceptInvite(String channelId) async {
    final resp = await _post('/v3.0/channels/$channelId/invite/accept',
        body: const {}, headers: _authHeaders());
    _assertOk(resp, 'acceptInvite');
    return _decodeJson(resp);
  }

  /// `POST /v3.0/channels/{channel_id}/invite/decline`; [block] also
  /// blocks the inviter.
  Future<void> declineInvite(String channelId, {bool block = false}) async {
    final resp = await _post('/v3.0/channels/$channelId/invite/decline',
        body: {if (block) 'block': true}, headers: _authHeaders());
    _assertOk(resp, 'declineInvite');
  }

  /// `DELETE /v3.0/channels/{channel_id}/invites/{user_id}`.
  Future<void> cancelInvite(String channelId, String userId) async {
    final resp = await _client.delete(
        baseUrl.resolve('/v3.0/channels/$channelId/invites/$userId'),
        headers: _authHeaders());
    _assertOk(resp, 'cancelInvite');
  }

  /// `POST /v3.0/channels/blocks`, or `DELETE .../blocks/{user_id}`.
  Future<void> setBlocked(String userId, bool blocked) async {
    final resp = blocked
        ? await _post('/v3.0/channels/blocks',
            body: {'user_id': userId}, headers: _authHeaders())
        : await _client.delete(
            baseUrl.resolve('/v3.0/channels/blocks/$userId'),
            headers: _authHeaders());
    _assertOk(resp, 'setBlocked');
  }

  /// `POST /v3.0/channels/reports`; [messages] up to the chat's last 5,
  /// `{author, body, content_type, sent_at}`.
  Future<void> report(
      String userId, List<Map<String, Object?>> messages) async {
    final resp = await _post('/v3.0/channels/reports',
        body: {'user_id': userId, 'messages': messages},
        headers: _authHeaders());
    _assertOk(resp, 'report');
  }

  /// `POST /v3.0/contacts/lookup` — AUTH_CONTRACT §7.2.
  Future<List<ContactMatch>> lookupContacts(
      List<String> phoneHashes) async {
    final resp = await _post('/v3.0/contacts/lookup',
        body: {'phoneHashes': phoneHashes}, headers: _authHeaders());
    _assertOk(resp, 'lookupContacts');
    final json = _decodeJson(resp);
    final matches = json['matches'] as List<dynamic>? ?? [];
    return matches
        .cast<Map<String, dynamic>>()
        .map((m) => ContactMatch(
              phoneHash: m['phoneHash'] as String,
              userId: m['user_id'] as String,
              username: m['username'] as String?,
            ))
        .toList();
  }

  /// `GET /v3.0/push/vapid` — AUTH_CONTRACT §5.0. The server's VAPID
  /// public key (base64url, 87 chars), handed to the distributor on
  /// register so it only accepts pushes this server signed.
  Future<String> getVapidKey() async {
    final resp = await _get('/v3.0/push/vapid', headers: _authHeaders());
    _assertOk(resp, 'getVapidKey');
    return _decodeJson(resp)['vapidPublicKey'] as String;
  }

  /// `POST /v3.0/push/topic` — AUTH_CONTRACT §5.1. Registers the Web
  /// Push [endpoint] with the device's [p256dh] / [auth] keys, or a gms
  /// build's [fcmToken] (decision 209); neither deregisters this
  /// `(user_id, deviceId)`.
  Future<void> registerPushTopic({
    required String? endpoint,
    String? p256dh,
    String? auth,
    String? fcmToken,
  }) async {
    final resp = await _post('/v3.0/push/topic',
        body: fcmToken != null
            ? {'fcmToken': fcmToken}
            : endpoint == null
                ? {'endpoint': null}
                : {'endpoint': endpoint, 'p256dh': p256dh, 'auth': auth},
        headers: _authHeaders());
    _assertOk(resp, 'registerPushTopic');
  }

  /// `POST /v3.0/auth/phone/rebind/start` — AUTH_CONTRACT §9.2.
  Future<OtpSendResult> startPhoneRebind({required String newPhone}) async {
    final resp = await _post('/v3.0/auth/phone/rebind/start',
        body: {'newPhone': newPhone}, headers: _authHeaders());
    _assertOk(resp, 'startPhoneRebind');
    final json = _decodeJson(resp);
    return OtpSendResult(
      sessionId: json['rebindSessionId'] as String,
      retryAfter: Duration(seconds: json['resendAfterSec'] as int),
      expiresIn: Duration(seconds: json['expiresInSec'] as int),
    );
  }

  /// `POST /v3.0/auth/phone/rebind/verify` — AUTH_CONTRACT §9.3.
  Future<Map<String, dynamic>> verifyPhoneRebind({
    required String rebindSessionId,
    required String code,
  }) async {
    final resp = await _post('/v3.0/auth/phone/rebind/verify',
        body: {'rebindSessionId': rebindSessionId, 'code': code},
        headers: _authHeaders());
    _assertOk(resp, 'verifyPhoneRebind');
    return _decodeJson(resp);
  }

  /// `POST /v3.0/users/me/delete` — AUTH_CONTRACT §8.2.
  Future<void> deleteAccount({required String confirmation}) async {
    final resp = await _post('/v3.0/users/me/delete',
        body: {'confirmation': confirmation}, headers: _authHeaders());
    _assertOk(resp, 'deleteAccount');
  }

  /// `PUT /v3.0/keys/me` — only public material; ownership comes from auth.
  Future<E2eeKeyPublication> publishDeviceKeys(E2eeKeyUpload upload) async {
    final resp = await _client.put(baseUrl.resolve('/v3.0/keys/me'),
        headers: _authHeaders(), body: jsonEncode(upload.toJson()));
    _assertOk(resp, 'publishDeviceKeys');
    final result = E2eeKeyPublication.fromJson(jsonDecode(resp.body));
    if ((_deviceId != null && result.bundle.deviceId != _deviceId) ||
        result.bundle.identityKey != upload.identityKey ||
        result.bundle.registrationId != upload.registrationId) {
      throw const FormatException(
          'Published device-key bundle does not match upload');
    }
    return result;
  }

  /// `GET /v3.0/keys/{userId}` — directory only, no one-time keys.
  Future<List<E2eeDeviceBundle>> getDeviceKeys(String userId) async {
    final resp = await _get(_deviceKeysPath(userId), headers: _authHeaders());
    _assertOk(resp, 'getDeviceKeys');
    return decodeE2eeDirectory(jsonDecode(resp.body));
  }

  /// `POST /v3.0/keys/{userId}/claim` — consumes at most one prekey.
  Future<E2eeKeyClaim> claimDeviceKeys(
    String userId, {
    required String deviceId,
    required String generation,
  }) async {
    final path = _deviceKeysPath(userId);
    validateE2eeDeviceId(deviceId);
    validateE2eeGeneration(generation);
    final resp = await _post('$path/claim',
        headers: _authHeaders(),
        body: {'deviceId': deviceId, 'generation': generation});
    _assertOk(resp, 'claimDeviceKeys');
    final result = E2eeKeyClaim.fromJson(jsonDecode(resp.body));
    if (result.bundle.deviceId != deviceId ||
        result.bundle.generation != generation) {
      throw const FormatException(
          'Claimed device-key bundle does not match request');
    }
    return result;
  }

  /// What the Rust core asks of the server: a GET, or a POST of [body].
  Future<(int, List<int>)> ask(String path, String? body) async {
    final uri = baseUrl.resolve(path);
    final headers = _authHeaders();
    final resp = body == null
        ? await _client.get(uri, headers: headers)
        : await _client.post(uri, headers: headers, body: body);
    return (resp.statusCode, resp.bodyBytes);
  }

  String _deviceKeysPath(String userId) {
    if (!RegExp(r'^[0-9a-f]{9}$').hasMatch(userId)) {
      throw const FormatException('Invalid device-key userId');
    }
    return '/v3.0/keys/${Uri.encodeComponent(userId)}';
  }

  // ---- HTTP helpers ---------------------------------------------------

  Map<String, String> _authHeaders() {
    final key = _accesskey;
    if (key == null) {
      throw StateError('AuthClient: no accesskey — not signed in');
    }
    return {
      'Authorization': 'Bearer $key',
      'Content-Type': 'application/json',
      'Accept': 'application/json',
      ...attestationHeader(this),
    };
  }

  Future<http.Response> _post(
    String path, {
    required Map<String, dynamic> body,
    Map<String, String>? headers,
  }) {
    final uri = baseUrl.resolve(path);
    return _client.post(
      uri,
      headers: headers ??
          const {
            'Content-Type': 'application/json',
            'Accept': 'application/json',
          },
      body: jsonEncode(body),
    );
  }

  Future<http.Response> _get(
    String path, {
    required Map<String, String> headers,
  }) {
    final uri = baseUrl.resolve(path);
    return _client.get(uri, headers: headers);
  }

  Future<http.Response> _patch(
    String path, {
    required Map<String, dynamic> body,
    required Map<String, String> headers,
  }) {
    final uri = baseUrl.resolve(path);
    return _client.patch(uri, headers: headers, body: jsonEncode(body));
  }

  Map<String, dynamic> _decodeJson(http.Response resp) {
    return jsonDecode(resp.body) as Map<String, dynamic>;
  }

  void _assertOk(http.Response resp, String method) {
    if (resp.statusCode >= 200 && resp.statusCode < 300) return;
    final code = _tryParseErrorCode(resp);
    print('AuthClient: $method answered ${resp.statusCode}'
        '${code == null ? '' : ' $code'}');
    throw AuthClientException(
      method,
      resp.statusCode,
      code,
      _tryParseErrorMessage(resp),
    );
  }

  String? _tryParseErrorCode(http.Response resp) {
    try {
      final json = jsonDecode(resp.body) as Map<String, dynamic>;
      final err = json['error'] as Map<String, dynamic>?;
      return err?['code'] as String?;
    } catch (_) {
      return null;
    }
  }

  String? _tryParseErrorMessage(http.Response resp) {
    try {
      final json = jsonDecode(resp.body) as Map<String, dynamic>;
      final err = json['error'] as Map<String, dynamic>?;
      return err?['message'] as String?;
    } catch (_) {
      return null;
    }
  }
}

/// Structured error from any AuthClient call.
class AuthClientException implements Exception {
  final String method;
  final int statusCode;
  final String? errorCode;
  final String? message;

  const AuthClientException(
      this.method, this.statusCode, this.errorCode, this.message);

  @override
  String toString() {
    final code = errorCode ?? 'http_$statusCode';
    final msg = message ?? '';
    return 'AuthClientException($method): $code — $msg';
  }

  /// True if this is a rate-limit error (429).
  bool get isRateLimited => statusCode == 429;

  /// True if this is an auth failure (401).
  bool get isAuthFailure => statusCode == 401;
}

/// The code text: its sender, as a phone shows it, and its words.
typedef OtpSms = ({String from, String text});

class OtpSendResult {
  final String sessionId;
  final Duration retryAfter;
  final Duration expiresIn;

  /// What the code text looks like, as the server has it. Null when it does
  /// not say.
  final OtpSms? sms;

  const OtpSendResult({
    required this.sessionId,
    required this.retryAfter,
    required this.expiresIn,
    this.sms,
  });

  factory OtpSendResult._fromJson(Map<String, dynamic> json) => OtpSendResult(
        sessionId: json['sessionId'] as String,
        retryAfter: Duration(seconds: json['resendAfterSec'] as int),
        expiresIn: Duration(seconds: json['expiresInSec'] as int),
        sms: switch (json['sms']) {
          {'from': final String from, 'text': final String text} => (
              from: from,
              text: text
            ),
          _ => null,
        },
      );
}

class OtpVerifyResult {
  final String accesskey;
  final String refreshToken;
  final String userId;
  final Duration accesskeyTtl;
  final Duration refreshTokenTtl;
  final bool isNewUser;

  /// The account's current username, or null when the mandatory
  /// "choose username" step (AUTH_CONTRACT §2.4) is still outstanding.
  /// Always null for a fresh signup.
  final String? username;

  /// Server-provided default channel (mock-server seed-peer feature).
  /// Null on production servers. Client uses this to bootstrap a local
  /// channel row on first login against the mock server.
  final String? defaultChannelId;

  const OtpVerifyResult({
    required this.accesskey,
    required this.refreshToken,
    required this.userId,
    required this.accesskeyTtl,
    required this.refreshTokenTtl,
    required this.isNewUser,
    this.username,
    this.defaultChannelId,
  });
}

class SessionRefreshResult {
  final String userId;
  final String accesskey;
  final String refreshToken;
  final int accesskeyExpiresAt;
  final int refreshTokenExpiresAt;

  const SessionRefreshResult({
    required this.userId,
    required this.accesskey,
    required this.refreshToken,
    required this.accesskeyExpiresAt,
    required this.refreshTokenExpiresAt,
  });
}

class ContactMatch {
  final String phoneHash;
  final String userId;
  final String? username;

  const ContactMatch({
    required this.phoneHash,
    required this.userId,
    this.username,
  });
}

/// Result of a `/v3.0/users/username/check` lookup. `reason` is one of
/// `"taken"`, `"reserved"`, `"rate_limited"`, `"validation_failed"`
/// when [available] is false. When the endpoint isn't shipped yet the
/// client returns `available=true, reason=null` so the UI doesn't
/// block on a 404 — the eventual `PATCH` will still surface a
/// uniqueness conflict if one exists.
class UsernameAvailability {
  final bool available;
  final String? reason;

  const UsernameAvailability({
    required this.available,
    this.reason,
  });
}
