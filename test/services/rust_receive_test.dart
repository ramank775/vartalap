/// Two phones that talk over real encryption and lose, repeat and damage ops,
/// one of them receiving with the Rust core (rust/store) on the database the
/// Dart code reads and sends from. Needs
/// `cargo build --manifest-path rust/Cargo.toml --examples`.
library vartalap.services.rust_receive_test;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:fixnum/fixnum.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:vartalap/services/message_crypto.dart';
import 'package:vartalap_crypto/vartalap_crypto.dart';
import 'package:vartalap_proto/vartalap_proto.dart' as pb;
import 'package:vartalap_store/vartalap_store.dart';
import 'package:vartalap_sync/vartalap_sync.dart';
import 'package:vartalap_transport/vartalap_transport.dart';

const _binary = 'rust/target/debug/examples/receive';
const _group = '0190aaaa-bbbb-7ccc-8ddd-eeeeffff0001';
const _start = 1800000000000;

/// What the server knows of each phone's keys.
final _published = <String, (String, Map<String, dynamic>)>{};

E2eeKeyClaim _claim(String user, {bool take = true}) {
  final (device, keys) = _published[user]!;
  final preKeys = keys['preKeys'] as List;
  return E2eeKeyClaim.fromJson({
    for (final k in ['identityKey', 'registrationId', 'signedPreKey'])
      k: keys[k],
    'deviceId': device,
    'generation': '7f1c2b3a-0000-4000-8000-000000000001',
    'preKey': preKeys.isEmpty || !take ? null : preKeys.removeAt(0),
  });
}

/// Hands the group keys that go out ahead of an op to the test.
class _Wire implements Transport {
  final sent = <OutboundFrame>[];
  @override
  Future<void> send(OutboundFrame frame) async => sent.add(frame);
  @override
  Stream<AckFrame> get acks => const Stream.empty();
  @override
  Stream<TransportState> get state => const Stream.empty();
  @override
  TransportState get currentState => TransportState.connected;
}

class _Phone {
  final String user;
  final String device;
  final Uint8List key;
  final String path;
  final ChatStore store;
  final E2eeRecordStore records;
  final E2eeCrypto keys;
  final MessageCrypto crypto;
  final _Wire wire;
  final FakeClock clock;
  final pushes = StreamController<InboundEnvelope>.broadcast();
  late final InboundReceiver receiver;

  /// Who receives: the Rust core, or the Dart code.
  bool rust = false;

  _Phone._(this.user, this.device, this.key, this.path, this.store,
      this.records, this.keys, this.crypto, this.wire, this.clock);

  static Future<_Phone> on(
      Directory dir, String user, String device, FakeClock clock) async {
    final random = Random.secure();
    final key = Uint8List.fromList(List.generate(32, (_) => random.nextInt(256)));
    final path = '${dir.path}/$user.db';
    final store = await ChatStore.open(path: path, selfUserId: user);
    await E2eeRecordStore.createSchema(store.db);
    final records =
        E2eeRecordStore(store.db, accountId: user, wrappingKey: key);
    await store.db.transaction((t) async {
      final s = SignalStores(records.forTransaction(t));
      await s.createIdentity();
      await s.addPreKeys(20);
    });
    _published[user] = (device, (await SignalStores(records).upload()).toJson());
    final keys = E2eeCrypto(
      db: store.db,
      records: records,
      selfUserId: user,
      selfDeviceId: device,
      directory: (u) async => [_claim(u, take: false).bundle],
      claim: (u, _, __) async => _claim(u),
    );
    final wire = _Wire();
    final crypto = MessageCrypto(
        crypto: keys, store: store, ws: wire, selfUserId: user, clock: clock);
    final phone = _Phone._(
        user, device, key, path, store, records, keys, crypto, wire, clock);
    phone.receiver = InboundReceiver(
      store: store,
      pushes: phone.pushes.stream,
      localUserId: user,
      clock: clock,
      open: crypto.open,
      applied: crypto.applied,
      undecryptable: crypto.requestResend,
    );
    await phone.receiver.start();
    return phone;
  }

  Future<void> close() async {
    await receiver.stop();
    await pushes.close();
    await keys.close();
    await store.close();
  }

  Future<void> receive(InboundEnvelope env) async {
    if (!rust) {
      pushes.add(env);
      await receiver.drainPending();
      return;
    }
    await ask({
      'env': {
        'op': env.opId,
        'channel': env.channelId,
        'user': env.senderUserId,
        'device': env.senderDeviceId,
        'peer': env.peer,
        'payload': env.payload,
        'ephemeral': env.ephemeral,
        'ttl': env.ttlSec,
        'flags': env.flags,
        'at': env.serverTimestampMs,
      }
    });
  }

  Future<List<String>> ask(Map<String, Object?> job) async {
    final process = await Process.start(_binary, []);
    process.stdin.write(jsonEncode({
      ...job,
      'db': path,
      'user': user,
      'device': device,
      'key': key,
      'read_receipts': true,
      'asked': <Object>[],
      'now': clock.nowMs(),
    }));
    await process.stdin.close();
    final [out, error] = await Future.wait([
      process.stdout.transform(utf8.decoder).join(),
      process.stderr.transform(utf8.decoder).join(),
    ]);
    expect(await process.exitCode, 0, reason: error);
    final answer = jsonDecode(out) as Map<String, Object?>;
    expect(answer['effects'], isNotNull, reason: '$answer');
    return (answer['effects'] as List).cast<String>();
  }

  Future<List<Map<String, Object?>>> rows(String table) =>
      store.db.query(table);

  /// Everything queued goes out, sealed: what the server would fan out.
  Future<List<(Set<String> to, InboundEnvelope)>> flush() async {
    final out = <(Set<String>, InboundEnvelope)>[];
    for (final op in await store.selectDispatchable(now: clock.nowMs())) {
      final dm = isDmChannelId(op.resourceId);
      final peer = !dm
          ? null
          : op.peer ?? await store.dmPeer(op.resourceId, user);
      final sealed = await crypto.seal(op, peer);
      for (final frame in wire.sent) {
        out.add((
          {frame.peer!},
          _env(frame.ops.single.opId, frame.resourceId, frame.peer!,
              frame.ops.single.payload, frame.ops.single.flags, 0)
        ));
      }
      wire.sent.clear();
      final to = dm
          ? {peer!}
          : {
              for (final m in await store.fetchChannelMembers(op.resourceId))
                if (m.userId != user) m.userId
            };
      final at = clock.nowMs();
      out.add((
        to,
        _env(op.opId, op.resourceId, peer ?? '', sealed,
            FrameClass.message.flags, ttlSecOf(op))
      ));
      // the server's ACK
      if (op.targetMessageId case final String id
          when op.kind == OpKind.chatPayload) {
        await store.applyAckSuccess(
            opId: op.opId, messageId: id, serverTimestampMs: at, nowMs: at);
      } else {
        await store.applyMessageOpAck(
            opId: op.opId,
            kind: op.kind,
            messageId: op.targetMessageId,
            nowMs: at);
      }
      clock.advance(const Duration(milliseconds: 5));
    }
    return out;
  }

  InboundEnvelope _env(String op, String channel, String peer, List<int> payload,
          int flags, int ttl) =>
      InboundEnvelope(
          opId: op,
          channelId: channel,
          senderUserId: user,
          senderDeviceId: device,
          peer: peer,
          payload: payload,
          flags: flags,
          ttlSec: ttl,
          serverTimestampMs: clock.nowMs());

  late final ids = Uuid7Gen(userIdBits: Uuid7Gen.parseUserIdHex(user));

  /// As ChatService queues a payload.
  Future<String> queue(String channel, pb.ChatPayload chat,
      {String? peer, String kind = OpKind.chatPayload, String? target}) async {
    final now = clock.nowMs();
    final op = OutboundOpRow(
        opId: ids.next(nowMs: now),
        transport: OpTransport.ws,
        kind: kind,
        restMethod: null,
        restPath: null,
        resourceId: channel,
        payload: chat.writeToBuffer(),
        status: OpStatus.pending,
        attempts: 0,
        nextRetryAt: now,
        dispatchedAt: null,
        lastError: null,
        acknowledgedAt: null,
        createdAt: now,
        targetMessageId: target,
        targetChannelId: channel,
        peer: peer);
    await store.enqueueOutboundOp(op);
    return op.opId;
  }

  Future<void> group(List<String> members) async {
    await store.insertChannel(
        channelId: _group, kind: 'group', ownerUserId: user, createdAt: 1);
    for (final member in members) {
      await store.insertChannelMember(
          channelId: _group, userId: member, role: 'member', joinedAt: 1);
    }
  }
}

void main() {
  sqfliteFfiInit();
  final built = File(_binary).existsSync();
  // CI builds it; a silent skip there would hide a break
  final skip = built || Platform.environment['CI'] == 'true'
      ? null
      : 'cargo build --manifest-path rust/Cargo.toml --examples';

  const alice = '0a11ce001', bob = '0b0b00002';
  late Directory dir;
  late FakeClock clock;
  late _Phone a, b;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('rust_receive');
    clock = FakeClock(_start);
    a = await _Phone.on(dir, alice, '0190aaaa-0000-4000-8000-00000000000a', clock);
    b = await _Phone.on(dir, bob, '0190aaaa-0000-4000-8000-00000000000b', clock);
  });
  tearDown(() async {
    await a.close();
    await b.close();
    await dir.delete(recursive: true);
  });

  for (final rust in [false, true]) {
    test(
        'a group receipt that comes twice from someone we have no chat with '
        'makes none, received by ${rust ? 'Rust' : 'Dart'}', () async {
      b.rust = rust;
      for (final phone in [a, b]) {
        await phone.group([alice, bob]);
      }
      await a.queue(
          dmChannelId(alice, bob),
          pb.ChatPayload(
              version: 1,
              type: pb.ChatPayloadType.TYPE_DELIVERY_RECEIPT,
              groupId: uuidBytes(_group),
              markerServerTimestampMs: Int64(_start)),
          peer: bob);
      final [(_, receipt)] = await a.flush();
      await b.receive(receipt);
      await b.receive(receipt);
      expect(
          [for (final c in await b.rows('channels')) c['channel_id']], [_group]);
      expect(await b.rows('messages'), isEmpty);
      expect(await b.rows('outbound_ops'), isEmpty);
    }, skip: rust ? skip : null);
  }
}
