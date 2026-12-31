/// Two phones that talk over real encryption and lose, repeat and damage ops,
/// one of them receiving with the Rust core (vartalap_core) on the database the
/// Dart code reads and sends from. Needs
/// `cargo build --manifest-path packages/vartalap_core/rust/Cargo.toml --examples`.
library vartalap.services.rust_receive_test;

import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:fixnum/fixnum.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:vartalap_proto/vartalap_proto.dart' as pb;
import 'package:vartalap_store/vartalap_store.dart';
import 'package:vartalap_sync/vartalap_sync.dart';
import 'package:vartalap_transport/vartalap_transport.dart';

import 'two_phones.dart';

void main() {
  sqfliteFfiInit();
  final built = File(kReceive).existsSync();
  // CI builds it; a silent skip there would hide a break
  final skip = built || Platform.environment['CI'] == 'true'
      ? null
      : 'cargo build --manifest-path packages/vartalap_core/rust/Cargo.toml --examples';

  const alice = '0a11ce001', bob = '0b0b00002';
  late Directory dir;
  late FakeClock clock;
  late Phone a, b;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('rust_receive');
    clock = FakeClock(kStart);
    a = await Phone.on(
        dir, alice, '0190aaaa-0000-4000-8000-00000000000a', clock);
    b = await Phone.on(dir, bob, '0190aaaa-0000-4000-8000-00000000000b', clock);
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
              groupId: uuidBytes(kGroup),
              markerServerTimestampMs: Int64(kStart)),
          peer: bob);
      final [(again: _, ops: [receipt])] = await a.flush();
      await b.receive(receipt);
      await b.receive(receipt);
      expect([for (final c in await b.rows('channels')) c['channel_id']],
          [kGroup]);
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
      Future<List<InboundEnvelope>> pass(Phone from, Phone to) async {
        final ops = [for (final op in await from.flush()) ...op.ops];
        for (final op in ops) {
          await to.receive(op);
        }
        return ops;
      }

      for (final channel in [dm, kGroup]) {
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
    a = await Phone.on(
        dir, alice, '0190aaaa-0000-4000-8000-0000000000aa', clock);
    await a.dm(bob);
    await a.write(dmChannelId(alice, bob), 'new phone');
    for (final op in await a.flush()) {
      await b.receiveTwice(op.ops.single);
    }
    final lines = await b.store.db.query('messages',
        where: "message_id LIKE 'sc-%'", orderBy: 'channel_id');
    expect([for (final line in lines) line['channel_id']],
        [kGroup, dmChannelId(alice, bob)]);
  }, skip: skip);
}

Future<void> _talk(Phone a, Phone b, FakeClock clock, Random random) async {
  T pick<T>(List<T> from) => from[random.nextInt(from.length)];
  bool once(int inHowMany) => random.nextInt(inHowMany) == 0;
  final dm = dmChannelId(a.user, b.user);
  for (final phone in [a, b]) {
    await phone.group([a.user, b.user]);
    await phone.dm(phone == a ? b.user : a.user);
  }
  final onTheWay = <(Phone, bool again, List<InboundEnvelope>)>[];
  var asked = 0;

  Future<void> send(Phone from) async {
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
    final channel = pick([dm, kGroup]);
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
      for (final channel in [dm, kGroup]) {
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
  Future<Set<Object?>> chat(Phone phone) async => {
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
