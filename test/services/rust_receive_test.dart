/// Two phones that talk over real encryption and lose, repeat and damage ops,
/// one of them receiving with the Rust core (vartalap_core) on the database the
/// Dart code reads and sends from. Needs
/// `cargo build --manifest-path packages/vartalap_core/rust/Cargo.toml --examples`.
library vartalap.services.rust_receive_test;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:fixnum/fixnum.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:vartalap/services/chat_service.dart';
import 'package:vartalap/services/message_crypto.dart';
import 'package:vartalap_crypto/vartalap_crypto.dart';
import 'package:vartalap_proto/vartalap_proto.dart' as pb;
import 'package:vartalap_store/vartalap_store.dart';
import 'package:vartalap_sync/vartalap_sync.dart';
import 'package:vartalap_transport/vartalap_transport.dart';

final _binary = Platform.environment['RUST_RECEIVE'] ??
    'packages/vartalap_core/rust/target/debug/examples/receive';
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
    final key =
        Uint8List.fromList(List.generate(32, (_) => random.nextInt(256)));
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
    _published[user] =
        (device, (await SignalStores(records).upload()).toJson());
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
    await _stored.close();
    await pushes.close();
    await keys.close();
    await store.close();
  }

  Future<void> _dart(InboundEnvelope env) async {
    pushes.add(env);
    await receiver.drainPending();
    // a new identity's line in the chat comes by a stream of its own
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }

  Future<void> receive(InboundEnvelope env) =>
      rust ? _rust(env, path) : _dart(env);

  /// Both receive [env], Rust on a copy, and must leave the same database.
  Future<void> receiveTwice(InboundEnvelope env) async {
    final copy = '$path.copy';
    if (File(copy).existsSync()) File(copy).deleteSync();
    await store.db.execute('VACUUM INTO ?', [copy]);
    await _dart(env);
    await _rust(env, copy);
    final db = await databaseFactoryFfi.openDatabase(copy,
        options: OpenDatabaseOptions(singleInstance: false));
    final got = await _all(db);
    await db.close();
    expect(got, await _all(store.db), reason: 'Rust, after ${env.opId}');
  }

  /// The receipts for [channel]: both queue them, Rust on a copy, and must
  /// leave the same database.
  Future<void> receipts(String channel,
      {required bool read, bool shown = true}) async {
    if (read) await store.markChannelRead(channel, clock.nowMs());
    final copy = '$path.copy';
    if (File(copy).existsSync()) File(copy).deleteSync();
    await store.db.execute('VACUUM INTO ?', [copy]);
    chat.readReceipts.value = shown;
    if (read) {
      await chat.markRead(channel);
    } else {
      _stored.add(channel);
      await chat.queueDeliveryReceiptsNow();
    }
    await ask({'receipts': channel, 'read': read, 'read_receipts': shown},
        path: copy);
    final db = await databaseFactoryFfi.openDatabase(copy,
        options: OpenDatabaseOptions(singleInstance: false));
    final got = await _all(db);
    await db.close();
    expect(got, await _all(store.db), reason: 'Rust, receipts read=$read');
  }

  final _stored = StreamController<String>.broadcast(sync: true);
  late final chat = ChatService(
    store: store,
    scheduler: SyncScheduler(
        store: store,
        wsTransport: _Wire(),
        restTransport: _Wire(),
        backoff: const FixedBackoff(Duration(milliseconds: 10))),
    authClient: AuthClient(baseUrl: Uri.parse('http://localhost'))
      ..restoreSession(accesskey: 'a', userId: user),
    wsTransport: WsTransport(
        endpoint: Uri.parse('ws://example.invalid/wss'),
        auth: AuthClient(baseUrl: Uri.parse('http://example.invalid'))),
    uuidGen: Uuid7Gen(userIdBits: Uuid7Gen.parseUserIdHex(user)),
    clock: clock,
  )..bindDeliverySource(_stored.stream);

  /// Every row of every table, but for what is chance: the ids of ops this
  /// phone makes, and what is in the key records.
  static Future<Map<String, List<String>>> _all(Database db) async => {
        for (final table in await db.query('sqlite_master',
            where: "type = 'table' AND name NOT LIKE 'sqlite_%'"))
          table['name'] as String: [
            for (final row in await db.query(table['name'] as String))
              jsonEncode({
                ...row,
                if (table['name'] == 'outbound_ops') 'op_id': '',
                if (table['name'] == 'e2ee_records') 'value': '',
              }),
          ]..sort()
      };

  Future<void> _rust(InboundEnvelope env, String path) async {
    await ask(path: path, {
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

  Future<List<String>> ask(Map<String, Object?> job, {String? path}) async {
    final process = await Process.start(_binary, []);
    process.stdin.write(jsonEncode({
      'db': path ?? this.path,
      'user': user,
      'device': device,
      'key': key,
      'read_receipts': true,
      'asked': <Object>[],
      'now': clock.nowMs(),
      ...job,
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

  Future<List<Object?>> held(String namespace) async => [
        for (final row in await rows('e2ee_records'))
          if (row['namespace'] == namespace) row['record_key']
      ];

  Future<void> lose(String namespace) => store.db
      .delete('e2ee_records', where: 'namespace = ?', whereArgs: [namespace]);

  Future<List<Map<String, Object?>>> rows(String table) =>
      store.db.query(table);

  /// Everything queued goes out, sealed: for each op what the server would
  /// fan out, the keys that go ahead of it first. [again]: it is a re-send.
  Future<List<({bool again, List<InboundEnvelope> ops})>> flush() async {
    final out = <({bool again, List<InboundEnvelope> ops})>[];
    // one op a chat at a time, until none waits
    for (var next = await store.selectDispatchable(now: clock.nowMs());
        next.isNotEmpty;
        next = await store.selectDispatchable(now: clock.nowMs())) {
      for (final op in next) {
        final peer = isDmChannelId(op.resourceId)
            ? op.peer ?? await store.dmPeer(op.resourceId, user)
            : null;
        final sealed = await crypto.seal(op, peer);
        final at = clock.nowMs();
        out.add((
          again: op.retryOf != null,
          ops: [
            for (final frame in wire.sent)
              _env(frame.ops.single.opId, frame.resourceId, frame.peer!,
                  frame.ops.single.payload, frame.ops.single.flags, 0),
            _env(op.opId, op.resourceId, peer ?? '', sealed,
                FrameClass.message.flags, ttlSecOf(op)),
          ]
        ));
        wire.sent.clear();
        // the server's ACK
        if (op.targetMessageId case final String id) {
          await store.applyAckSuccess(
              opId: op.opId, messageId: id, serverTimestampMs: at, nowMs: at);
        } else {
          await store.applyMessageOpAck(
              opId: op.opId, kind: op.kind, messageId: null, nowMs: at);
        }
        clock.advance(const Duration(milliseconds: 5));
      }
    }
    return out;
  }

  InboundEnvelope _env(String op, String channel, String peer,
          List<int> payload, int flags, int ttl) =>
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

  OutboundOpRow _op(String channel, pb.ChatPayload chat,
      {String? peer, String kind = OpKind.chatPayload, String? target}) {
    final now = clock.nowMs();
    return OutboundOpRow(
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
  }

  Future<void> queue(String channel, pb.ChatPayload chat, {String? peer}) =>
      store.enqueueOutboundOp(_op(channel, chat, peer: peer));

  /// Writes [body] in [channel], as ChatService does.
  Future<String> write(String channel, String body) async {
    final now = clock.nowMs();
    final id = ids.next(nowMs: now);
    await store.enqueueLocalMessage(
        message: MessageRow(
            messageId: id,
            channelId: channel,
            authorUserId: user,
            body: body,
            contentType: 'text/plain',
            replyToMessageId: null,
            isEdited: false,
            lastEditMs: null,
            tombstoned: false,
            tombstonePendingUntil: null,
            clientTimestampMs: now,
            serverTimestampMs: null,
            state: MessageState.pending,
            stateUpdatedAt: now),
        op: _op(
            channel,
            pb.ChatPayload(
                version: 1,
                type: pb.ChatPayloadType.TYPE_MESSAGE_CREATE,
                messageId: uuidBytes(id),
                body: body,
                contentType: 'text/plain'),
            target: id),
        nowMs: now);
    return id;
  }

  Future<void> dm(String peer) async {
    final id = dmChannelId(user, peer);
    await store.insertChannel(
        channelId: id, kind: 'one_to_one', ownerUserId: user, createdAt: 1);
    for (final (member, role) in [(user, 'owner'), (peer, 'member')]) {
      await store.insertChannelMember(
          channelId: id, userId: member, role: role, joinedAt: 1);
    }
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
      : 'cargo build --manifest-path packages/vartalap_core/rust/Cargo.toml --examples';

  const alice = '0a11ce001', bob = '0b0b00002';
  late Directory dir;
  late FakeClock clock;
  late _Phone a, b;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('rust_receive');
    clock = FakeClock(_start);
    a = await _Phone.on(
        dir, alice, '0190aaaa-0000-4000-8000-00000000000a', clock);
    b = await _Phone.on(
        dir, bob, '0190aaaa-0000-4000-8000-00000000000b', clock);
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
      final [(again: _, ops: [receipt])] = await a.flush();
      await b.receive(receipt);
      await b.receive(receipt);
      expect([for (final c in await b.rows('channels')) c['channel_id']],
          [_group]);
      expect(await b.rows('messages'), isEmpty);
      expect(await b.rows('outbound_ops'), isEmpty);
      expect(await b.held('inbox'), isEmpty);
    }, skip: rust ? skip : null);

    test(
        'a phone that lost its keys gets a message again, once, '
        'received by ${rust ? 'Rust' : 'Dart'}', () async {
      final dm = dmChannelId(alice, bob);
      a.rust = b.rust = rust;
      for (final phone in [a, b]) {
        await phone.group([alice, bob]);
        await phone.dm(phone == a ? bob : alice);
      }
      Future<List<InboundEnvelope>> pass(_Phone from, _Phone to) async {
        final ops = [for (final op in await from.flush()) ...op.ops];
        for (final op in ops) {
          await to.receive(op);
        }
        return ops;
      }

      for (final channel in [dm, _group]) {
        await a.write(channel, 'hello');
        await pass(a, b);
        await b.write(channel, 'hello too');
        await pass(b, a);
        await b.lose(channel == dm ? 'session' : 'sender_key');
        final id = await a.write(channel, 'and now?');
        await pass(a, b);
        expect(await b.store.fetchMessage(id), isNull);
        final [request] = await pass(b, a);
        // asked again by another op: it was sent again already
        await a.receive(request.as('01a3185c-0000-7000-82c2-c00000000010'));
        expect(await a.rows('outbound_ops'), hasLength(1));
        await pass(a, b);
        expect((await b.store.fetchMessage(id))?.body, 'and now?');
      }
      expect((await b.rows('messages')).map((m) => m['content_type']),
          isNot(contains(kUndecryptedType)));
    }, skip: rust ? skip : null);

    test(
        'an op that does not open changes no key, '
        'received by ${rust ? 'Rust' : 'Dart'}', () async {
      b.rust = rust;
      final dm = dmChannelId(alice, bob);
      await a.dm(bob);
      await a.write(dm, 'hello');
      final [(again: _, ops: [first])] = await a.flush();
      final keys = await b.rows('e2ee_records');
      final damaged = [...first.payload]..[first.payload.length - 1] ^= 4;
      await b.receive(first.withPayload(damaged));
      expect(await b.rows('e2ee_records'), keys);
      // this one decrypts, and only then turns out to be another op's
      await b.receive(first.as('01a3185c-0000-7000-8284-738000000010'));
      expect(await b.rows('e2ee_records'), keys);
      expect(await b.rows('messages'), hasLength(2));
    }, skip: rust ? skip : null);
  }

  final seeds = int.parse(Platform.environment['RUST_SEEDS'] ?? '6');
  for (var seed = 0; seed < seeds; seed++) {
    test('they talk on however badly the ops arrive, seed $seed', () async {
      await _talk(a, b, clock, Random(seed));
    }, skip: skip, timeout: const Timeout(Duration(minutes: 3)));
  }

  test('a phone with new keys: every chat with its user says so', () async {
    for (final phone in [a, b]) {
      await phone.group([alice, bob]);
      await phone.dm(phone == a ? bob : alice);
    }
    await a.write(dmChannelId(alice, bob), 'hello');
    for (final op in await a.flush()) {
      await b.receiveTwice(op.ops.single);
    }
    await a.close();
    await File(a.path).delete();
    a = await _Phone.on(
        dir, alice, '0190aaaa-0000-4000-8000-0000000000aa', clock);
    await a.dm(bob);
    await a.write(dmChannelId(alice, bob), 'new phone');
    for (final op in await a.flush()) {
      await b.receiveTwice(op.ops.single);
    }
    final lines = await b.store.db.query('messages',
        where: "message_id LIKE 'sc-%'", orderBy: 'channel_id');
    expect([for (final line in lines) line['channel_id']],
        [_group, dmChannelId(alice, bob)]);
  }, skip: skip);
}

Future<void> _talk(_Phone a, _Phone b, FakeClock clock, Random random) async {
  T pick<T>(List<T> from) => from[random.nextInt(from.length)];
  bool once(int inHowMany) => random.nextInt(inHowMany) == 0;
  final dm = dmChannelId(a.user, b.user);
  for (final phone in [a, b]) {
    await phone.group([a.user, b.user]);
    await phone.dm(phone == a ? b.user : a.user);
  }
  final onTheWay = <(_Phone, bool again, List<InboundEnvelope>)>[];
  var asked = 0;

  Future<void> send(_Phone from) async {
    for (final op in await from.flush()) {
      onTheWay.add((from == a ? b : a, op.again, op.ops));
    }
  }

  Future<void> deliver(int index, {bool well = false}) async {
    var (phone, again, ops) = onTheWay[index];
    if (again) {
      // an op is sent again only once (decision 188), so it must open: it
      // comes whole, after all that was sent before it
      for (int first;
          (first = onTheWay.indexWhere((o) => o.$1 == phone)) != index;
          index--) {
        await deliver(first, well: true);
      }
    }
    onTheWay.removeAt(index);
    if (!again && !well && once(asked == 0 ? 3 : 12)) {
      if (ops.length > 1) {
        ops = [ops.last]; // the group's key never came
      } else {
        final payload = Uint8List.fromList(ops.single.payload);
        payload[payload.length - 1 - random.nextInt(payload.length ~/ 2)] ^= 4;
        // a request to send again is not sealed, so no one could tell
        if (payload[2] != 5) ops = [ops.single.withPayload(payload)];
      }
    }
    for (final op in ops) {
      if (once(3)) {
        await phone.receiveTwice(op);
      } else {
        phone.rust = random.nextBool();
        await phone.receive(op);
      }
    }
    // the server gives it again
    if (once(6)) onTheWay.add((phone, false, ops));
    final waiting = await phone.store.db.query('messages',
        where: 'content_type = ?', whereArgs: [kUndecryptedType]);
    if (waiting.isNotEmpty) asked++;
    if (once(2)) {
      await phone.receipts(ops.last.channelId, read: once(2), shown: !once(4));
    }
  }

  for (var turn = 0; turn < 60; turn++) {
    clock.advance(Duration(seconds: random.nextInt(3)));
    final phone = pick([a, b]);
    final channel = pick([dm, _group]);
    final messages = await phone.store.db.query('messages',
        where: 'channel_id = ? AND content_type = ? AND tombstoned = 0 '
            'AND server_timestamp_ms IS NOT NULL',
        whereArgs: [channel, 'text/plain']);
    if (messages.isEmpty || once(2)) {
      await phone.write(channel, 'line $turn ${'é' * random.nextInt(60)}');
    } else {
      final id = pick(messages)['message_id'] as String;
      await phone.queue(
          channel,
          pb.ChatPayload(
              version: 1,
              type: pick([
                pb.ChatPayloadType.TYPE_REACTION_ADD,
                pb.ChatPayloadType.TYPE_REACTION_REMOVE,
                pb.ChatPayloadType.TYPE_MESSAGE_UPDATE,
              ]),
              messageId: uuidBytes(id),
              emoji: 'x',
              body: 'edited $turn'));
    }
    if (once(2)) await send(phone);
    while (onTheWay.length > 5) {
      await deliver(random.nextInt(onTheWay.length));
    }
  }
  // now all of it arrives, what was asked for again too
  for (var round = 0; round < 12; round++) {
    for (final phone in [a, b]) {
      for (final channel in [dm, _group]) {
        await phone.receipts(channel, read: false);
      }
      await send(phone);
    }
    if (onTheWay.isEmpty) break;
    while (onTheWay.isNotEmpty) {
      await deliver(0, well: true);
    }
    clock.advance(const Duration(seconds: 1));
  }
  expect(onTheWay, isEmpty, reason: 'they never finish');
  expect(asked, isPositive, reason: 'nothing was lost: no test of that');

  // the same chat on both phones, all of it delivered
  Future<Set<Object?>> chat(_Phone phone) async => {
        for (final row in await phone.rows('messages'))
          '${row['channel_id']} ${row['message_id']} '
              '${row['content_type'] == kUndecryptedType ? '?' : ''}'
      };
  final (onA, onB) = (await chat(a), await chat(b));
  expect(onA.difference(onB), isEmpty, reason: 'only on the first phone');
  expect(onB.difference(onA), isEmpty, reason: 'only on the second');
  expect(onA.join(), isNot(contains('?')));
  for (final phone in [a, b]) {
    expect(await phone.held('inbox'), isEmpty, reason: 'opened copies stay');
  }
  for (final phone in [a, b]) {
    final own = await phone.store.db.query('messages',
        where: 'author_user_id = ?', whereArgs: [phone.user]);
    expect(
        {for (final row in own) row['message_state']}
            .difference({'delivered', 'read'}),
        isEmpty);
  }
}

extension on InboundEnvelope {
  InboundEnvelope withPayload(List<int> payload) => _with(payload, opId);
  InboundEnvelope as(String opId) => _with(payload, opId);

  InboundEnvelope _with(List<int> payload, String opId) => InboundEnvelope(
      opId: opId,
      channelId: channelId,
      senderUserId: senderUserId,
      senderDeviceId: senderDeviceId,
      peer: peer,
      payload: payload,
      flags: flags,
      ttlSec: ttlSec,
      serverTimestampMs: serverTimestampMs);
}
