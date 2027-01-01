import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:vartalap_transport/vartalap_transport.dart';

import 'e2ee.dart';
import 'signal_store.dart';

/// Decision 188 framing of an encrypted `Envelope.payload`: this marker, a
/// version byte, a kind byte, then the Signal ciphertext. The server only
/// ever sees these bytes; its own events keep their 0x53 marker.
const int kSealedMarker = 0x45;

/// Sealed format v2 (decision 218): a binary plaintext header
/// ([E2eeOperationContext]). v1 is not read; the server timeline was
/// wiped when it went.
const int kSealedVersion = 2;
const int _kindPreKey = 1; // first 1:1 message to a phone (X3DH)
const int _kindSignal = 2; // 1:1 message on an established session
const int _kindGroup = 3; // a group message, one Sender Key ciphertext

/// First byte of a pairwise plaintext that hands over a Sender Key rather
/// than carrying a ChatPayload (whose first byte is always its `version`
/// tag, 0x08), then the group's channel id (16 bytes) and the Sender Key
/// distribution message (decision 218: binary, was JSON).
const int _groupKeyMarker = 0x4B;

/// The peer has no published phone yet (never opened the app since
/// signing up, or signed out everywhere): the op waits and retries.
class E2eeNoKeys implements Exception {
  final String userId;
  const E2eeNoKeys(this.userId);

  @override
  String toString() => 'No published device keys for $userId';
}

/// A sealed op that will never open here (a broken or missing session, a
/// group key that never came, a forged or moved ciphertext): the receiver
/// shows "Waiting for this message" and asks the sender to re-send it.
class E2eeUndecryptable implements Exception {
  final Object cause;
  const E2eeUndecryptable(this.cause);

  @override
  String toString() => 'Cannot decrypt: $cause';
}

/// The key directory, as `AuthClient` serves it (AUTH_CONTRACT §17) or the
/// mock server answers in process.
typedef DeviceDirectory = Future<List<E2eeDeviceBundle>> Function(
    String userId);
typedef DeviceKeyClaim = Future<E2eeKeyClaim> Function(
    String userId, String deviceId, String generation);

/// Seals this phone's ops and opens what arrives, over [SignalStores] in
/// the account database. Every ratchet step commits in one transaction
/// with what depends on it: the sealed bytes on the outbound row, the
/// opened payload staged for the receiver. Calls run one at a time.
class E2eeCrypto {
  final Database _db;
  final E2eeRecordStore _records;
  final String selfUserId;
  final String selfDeviceId;
  final DeviceDirectory _directory;
  final DeviceKeyClaim _claim;

  final _identityChanges = StreamController<String>.broadcast();

  /// Users whose security code just changed (decision 184): their chats
  /// get a "security code changed" line.
  Stream<String> get identityChanges => _identityChanges.stream;

  Future<void> _tail = Future.value();

  E2eeCrypto({
    required Database db,
    required E2eeRecordStore records,
    required this.selfUserId,
    required this.selfDeviceId,
    required DeviceDirectory directory,
    required DeviceKeyClaim claim,
  })  : _db = db,
        _records = records,
        _directory = directory,
        _claim = claim;

  Future<T> _serial<T>(Future<T> Function() body) {
    final run = _tail.then((_) => body());
    _tail = run.then((_) {}, onError: (_) {});
    return run;
  }

  Future<void> close() => _identityChanges.close();

  /// Seal [payload] for the 1:1 [peer]. [persist] runs in the ratchet's
  /// transaction, so the outbound row keeps exactly these bytes for its
  /// retries. With [onlyIfSession] (typing) nothing is fetched or claimed:
  /// null when there is no session yet.
  Future<Uint8List?> sealDm({
    required String opId,
    required String channelId,
    required String peer,
    required Uint8List payload,
    bool ephemeral = false,
    int ttlSec = 0,
    bool onlyIfSession = false,
    String retryOf = '',
    Future<void> Function(Transaction txn, Uint8List sealed)? persist,
  }) =>
      _serial(() => _sealPairwise(
            opId: opId,
            channelId: channelId,
            peer: peer,
            payload: payload,
            ephemeral: ephemeral,
            ttlSec: ttlSec,
            onlyIfSession: onlyIfSession,
            retryOf: retryOf,
            persist: persist,
          ));

  Future<Uint8List?> _sealPairwise({
    required String opId,
    required String channelId,
    required String peer,
    required Uint8List payload,
    bool ephemeral = false,
    int ttlSec = 0,
    bool onlyIfSession = false,
    String retryOf = '',
    Future<void> Function(Transaction txn, Uint8List sealed)? persist,
  }) async {
    final known = await _records.read('peer_device', peer);
    var device = known == null ? null : utf8.decode(known);
    PreKeyBundle? bundle;
    if (device == null ||
        !await SignalStores(_records)
            .canSendOn(signalAddress(peer, device))) {
      if (onlyIfSession) return null;
      // ponytail: one phone per account (183), so its first device is
      // the one; linked devices mean a ciphertext per device here.
      final devices = await _directory(peer);
      if (devices.isEmpty) throw E2eeNoKeys(peer);
      final claim =
          await _claim(peer, devices.first.deviceId, devices.first.generation);
      device = claim.bundle.deviceId;
      bundle = _bundleOf(claim);
    }
    final address = signalAddress(peer, device);
    final context = E2eeOperationContext(
      opId: opId,
      channelId: channelId,
      senderUserId: selfUserId,
      senderDeviceId: selfDeviceId,
      ephemeral: ephemeral,
      peer: peer,
      ttlSec: ttlSec,
    );
    final (sealed, changed) = await _db.transaction((txn) async {
      final records = _records.forTransaction(txn);
      final stores = SignalStores(records);
      if (bundle != null) {
        await SessionBuilder(stores, stores, stores, stores, address)
            .processPreKeyBundle(bundle);
        await records.write('peer_device', peer, utf8.encode(device!));
      }
      final message =
          await SessionCipher(stores, stores, stores, stores, address)
              .encrypt(context.encodePlaintext(payload, retryOf: retryOf));
      final sealed = Uint8List.fromList([
        kSealedMarker,
        kSealedVersion,
        message.getType() == CiphertextMessage.prekeyType
            ? _kindPreKey
            : _kindSignal,
        ...message.serialize(),
      ]);
      await persist?.call(txn, sealed);
      return (sealed, stores.changedIdentities);
    });
    changed.forEach(_identityChanges.add);
    return sealed;
  }

  /// Seal [payload] for the group [channelId]: one Sender Key ciphertext
  /// that every member opens (decision 188), stored once by the server.
  /// A member whose phone lacks this phone's current sender key gets it
  /// first, sealed pairwise as an op on their 1:1 channel ([dmChannel])
  /// and handed to [sendKey] to go out ahead of this one. A member gone
  /// since the last hand-out rotates the key, so they cannot read on.
  /// A member without keys yet is skipped; their phone asks for the key
  /// when a message will not open. With [onlyIfDistributed] (typing)
  /// nothing is handed out: null unless every member already has it.
  Future<Uint8List?> sealGroup({
    required String opId,
    required String channelId,
    required Set<String> members,
    required Uint8List payload,
    required String Function(String member) dmChannel,
    required String Function() newOpId,
    required Future<void> Function(
            String member, String channelId, String opId, Uint8List sealed)
        sendKey,
    bool ephemeral = false,
    int ttlSec = 0,
    bool onlyIfDistributed = false,
    String retryOf = '',
    Future<void> Function(Transaction txn, Uint8List sealed)? persist,
  }) =>
      _serial(() async {
        final self =
            SenderKeyName(channelId, signalAddress(selfUserId, selfDeviceId));
        final held = await _records.read('group_key_holders', channelId);
        var holders = held == null
            ? <String>{}
            : (jsonDecode(utf8.decode(held)) as List).cast<String>().toSet();
        if (holders.difference(members).isNotEmpty) {
          // Someone left: a fresh key only the remaining members get.
          await _db.transaction((txn) =>
              SignalStores(_records.forTransaction(txn))
                  .storeSenderKey(self, SenderKeyRecord()));
          holders = {};
        }
        final missing = members.difference(holders);
        if (onlyIfDistributed && missing.isNotEmpty) return null;
        if (members.isEmpty) {
          // Everyone else left: no hand-out below creates the fresh key,
          // so create it here, or the send could never seal.
          await _db.transaction((txn) =>
              GroupSessionBuilder(SignalStores(_records.forTransaction(txn)))
                  .create(self));
        }
        for (final member in missing) {
          final distribution = await _db.transaction((txn) =>
              GroupSessionBuilder(SignalStores(_records.forTransaction(txn)))
                  .create(self));
          final keyOpId = newOpId();
          final keyChannel = dmChannel(member);
          try {
            final sealed = await _sealPairwise(
              opId: keyOpId,
              channelId: keyChannel,
              peer: member,
              payload: Uint8List.fromList([
                _groupKeyMarker,
                ...uuidBytes(channelId),
                ...distribution.serialize(),
              ]),
            );
            await sendKey(member, keyChannel, keyOpId, sealed!);
          } on E2eeNoKeys {
            continue;
          }
          holders.add(member);
        }
        final context = E2eeOperationContext(
          opId: opId,
          channelId: channelId,
          senderUserId: selfUserId,
          senderDeviceId: selfDeviceId,
          ephemeral: ephemeral,
          ttlSec: ttlSec,
        );
        return _db.transaction((txn) async {
          final records = _records.forTransaction(txn);
          await records.write('group_key_holders', channelId,
              utf8.encode(jsonEncode(holders.toList()..sort())));
          final ciphertext = await GroupCipher(SignalStores(records), self)
              .encrypt(context.encodePlaintext(payload, retryOf: retryOf));
          final sealed = Uint8List.fromList(
              [kSealedMarker, kSealedVersion, _kindGroup, ...ciphertext]);
          await persist?.call(txn, sealed);
          return sealed;
        });
      });

  /// A member's phone asked again (it could not open one of ours): hand it
  /// the current key with the next group send.
  Future<void> forgetKeyHolder(String channelId, String member) =>
      _serial(() async {
        final held = await _records.read('group_key_holders', channelId);
        if (held == null) return;
        final holders = (jsonDecode(utf8.decode(held)) as List).cast<String>()
          ..remove(member);
        await _db.transaction((txn) => _records.forTransaction(txn).write(
            'group_key_holders', channelId, utf8.encode(jsonEncode(holders))));
      });

  static PreKeyBundle _bundleOf(E2eeKeyClaim claim) {
    Uint8List bytes(String b64) => base64.decode(b64);
    final b = claim.bundle;
    final preKey = claim.preKey;
    return PreKeyBundle(
      b.registrationId,
      1,
      preKey?.id,
      preKey == null ? null : Curve.decodePoint(bytes(preKey.publicKey), 0),
      b.signedPreKey.id,
      Curve.decodePoint(bytes(b.signedPreKey.publicKey), 0),
      bytes(b.signedPreKey.signature),
      IdentityKey.fromBytes(bytes(b.identityKey), 0),
    );
  }

  static String _inboxKey(InboundEnvelope env) =>
      '${env.channelId}/${env.senderUserId}/${env.senderDeviceId}/${env.opId}';

  /// The ChatPayload bytes sealed in [env]. Throws on anything that is not
  /// a sealed payload or does not authenticate against the envelope's own
  /// op, channel and sender; the transaction then rolls back every library
  /// write. A stored op's payload is staged until [applied], so a crash or
  /// a re-delivery never needs a second ratchet step.
  ///
  /// A pairwise op that hands over a group key is processed here and opens
  /// to an empty payload: there is nothing for the receiver to apply, and
  /// a re-delivery opens empty again without touching the ratchet.
  /// Throws [E2eeUndecryptable] for an op that will never open here; any
  /// other failure (the database) may pass, so the op stays unhandled.
  Future<({Uint8List payload, String retryOf})> open(InboundEnvelope env) =>
      _serial(() async {
        final context = E2eeOperationContext(
          opId: env.opId,
          channelId: env.channelId,
          senderUserId: env.senderUserId,
          senderDeviceId: env.senderDeviceId,
          ephemeral: env.ephemeral,
          peer: env.peer,
          ttlSec: env.ttlSec,
        );
        Future<({Uint8List payload, String retryOf})?> opened() async {
          if (await _records.read('keys_taken', _inboxKey(env)) != null) {
            return (payload: Uint8List(0), retryOf: '');
          }
          final staged = await _records.read('inbox', _inboxKey(env));
          return staged == null ? null : context.decodeAuthenticated(staged);
        }

        if (await opened() case final before?) return before;
        try {
          final (opened, changed) = await _open(env, context);
          changed.forEach(_identityChanges.add);
          return opened;
        } on DatabaseException {
          rethrow;
        } catch (e) {
          // Another engine (a push wake beside the hourly check) may have
          // opened it since we looked, and an op opens only once.
          if (await opened() case final since?) return since;
          throw E2eeUndecryptable(e);
        }
      });

  Future<(({Uint8List payload, String retryOf}), Set<String>)> _open(
      InboundEnvelope env, E2eeOperationContext context) async {
    final p = env.payload;
    if (p.length < 4 || p[0] != kSealedMarker || p[1] != kSealedVersion) {
      throw const FormatException('Not an end-to-end encrypted payload');
    }
    final kind = p[2];
    final body = Uint8List.fromList(p.sublist(3));
    final sender = signalAddress(env.senderUserId, env.senderDeviceId);
    return _db.transaction((txn) async {
      final records = _records.forTransaction(txn);
      final stores = SignalStores(records);
      final cipher = SessionCipher(stores, stores, stores, stores, sender);
      final plain = switch (kind) {
        _kindPreKey => await cipher.decrypt(PreKeySignalMessage(body)),
        _kindSignal =>
          await cipher.decryptFromSignal(SignalMessage.fromSerialized(body)),
        _kindGroup =>
          await GroupCipher(stores, SenderKeyName(env.channelId, sender))
              .decrypt(body),
        _ => throw FormatException('Unknown sealed payload kind $kind'),
      };
      final opened = context.decodeAuthenticated(plain);
      final payload = opened.payload;
      if (kind != _kindGroup) {
        // A message from a phone proves it is that user's current one.
        await records.write(
            'peer_device', env.senderUserId, utf8.encode(env.senderDeviceId));
      }
      if (kind != _kindGroup &&
          payload.isNotEmpty &&
          payload[0] == _groupKeyMarker) {
        await GroupSessionBuilder(stores).process(
            SenderKeyName(uuidText(payload.sublist(1, 17)), sender),
            SenderKeyDistributionMessageWrapper.fromSerialized(
                payload.sublist(17)));
        await records.write('keys_taken', _inboxKey(env), Uint8List(1));
        return ((payload: Uint8List(0), retryOf: ''), stores.changedIdentities);
      }
      if (!env.ephemeral) {
        await records.write('inbox', _inboxKey(env), plain);
      }
      return (opened, stores.changedIdentities);
    });
  }

  /// Logged with each sealed op, inside its transaction ([txn]), so a
  /// recipient whose phone cannot open it can have it once more (decision
  /// 188) for as long as the server keeps it. Plaintext, so in the
  /// encrypted records.
  Future<void> rememberSent(
          Transaction txn, String opId, Map<String, Object?> op) =>
      _records.forTransaction(txn).write('sent', opId,
          utf8.encode(jsonEncode({...op, 'at': DateTime.now().millisecondsSinceEpoch})));

  /// How often an op is sent again at most, each time for the one before it.
  static const _times = 4;

  /// The op to send again for [opId], at most once for each: null when unknown
  /// (never logged, or trimmed), or sent again before. [opId] may be one that
  /// was sent again itself: what comes back is the first one, with its id and
  /// [at] when the one asked for went out.
  Future<({String opId, int? at, Map<String, dynamic> op})?> takeForResend(
          String opId) =>
      _serial(() => _db.transaction((txn) async {
            final records = _records.forTransaction(txn);
            Future<Map<String, dynamic>?> read(String id) async {
              final bytes = await records.read('sent', id);
              return bytes == null
                  ? null
                  : jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
            }

            Future<void> write(String id, Map<String, dynamic> op) =>
                records.write('sent', id, utf8.encode(jsonEncode(op)));
            final asked = await read(opId);
            if (asked == null || asked['resent'] == true) return null;
            await write(opId, {...asked, 'resent': true});
            final first = asked['of'] as String? ?? opId;
            final op = await read(first);
            final times = (op?['times'] as int? ?? 0) + 1;
            if (op == null || _expired(op) || times > _times) return null;
            await write(first, {...op, 'times': times});
            return (opId: first, at: asked['at'] as int?, op: op);
          }));

  /// A timed message's (decision 222) whose time is up.
  static bool _expired(Map<String, dynamic> op) {
    final at = op['at'], ttl = op['ttl'];
    return at is int &&
        ttl is int &&
        at + ttl * 1000 <= DateTime.now().millisecondsSinceEpoch;
  }

  /// Drop logged ops sent before [cutoffMs] (the server's own retention),
  /// and timed messages whose time is up.
  Future<void> forgetSentBefore(int cutoffMs) => _serial(() async {
        final stale = <String>[];
        for (final opId in await _records.keys('sent')) {
          final bytes = await _records.read('sent', opId);
          final op = bytes == null
              ? const <String, dynamic>{}
              : jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
          final at = op['at'];
          if (at is! int || at < cutoffMs || _expired(op)) stale.add(opId);
        }
        if (stale.isEmpty) return;
        await _db.transaction((txn) async {
          final records = _records.forTransaction(txn);
          for (final opId in stale) {
            await records.remove('sent', opId);
          }
        });
      });

  /// The 60-digit safety number for this phone and [peerUserId] (Signal's
  /// numeric fingerprint over both identity keys): the same on both
  /// phones, so two people can compare. Null before any message has
  /// pinned the peer's key.
  Future<String?> safetyNumber(String peerUserId) async {
    final stores = SignalStores(_records);
    final remote =
        await stores.getIdentity(SignalProtocolAddress(peerUserId, 1));
    if (remote == null) return null;
    final local = (await stores.getIdentityKeyPair()).getPublicKey();
    return NumericFingerprintGenerator(5200)
        .createFor(2, Uint8List.fromList(utf8.encode(selfUserId)), local,
            Uint8List.fromList(utf8.encode(peerUserId)), remote)
        .displayableFingerprint
        .getDisplayText();
  }

  /// [userId]'s phone could not open what this one sent: start a fresh
  /// session with [deviceId] (its current phone) on the next send. The
  /// old one is archived, not deleted (decision 261), so what that phone
  /// already sent on it still opens here. Once is enough for all that went
  /// before, [sentAt] or earlier: they may ask for hundreds, and with a session
  /// for each they would lose the good ones (decision 439).
  Future<void> resetSession(String userId, String deviceId, {int? sentAt}) =>
      _serial(() => _db.transaction((txn) async {
            final records = _records.forTransaction(txn);
            final address = signalAddress(userId, deviceId);
            final now = DateTime.now().millisecondsSinceEpoch;
            final at = await records.read('session_reset', '$address');
            final last = at == null ? null : int.tryParse(utf8.decode(at));
            // one from the future: the clock was set back
            if (last != null && sentAt != null && sentAt < last && last <= now) {
              return;
            }
            await SignalStores(records).archiveSession(address);
            await records.write(
                'session_reset', '$address', utf8.encode('$now'));
            await records.write('peer_device', userId, utf8.encode(deviceId));
          }));

  /// The receiver applied [env]: its staged payload can go.
  Future<void> applied(InboundEnvelope env) => _db.transaction(
      (txn) => _records.forTransaction(txn).remove('inbox', _inboxKey(env)));
}
