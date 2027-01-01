/// What the sending in Rust (packages/vartalap_core/rust/core/src/outbox.rs) does
/// with more than a message to someone it knows: keys to ask for, a refusal, too
/// many tries, a large group, a note to oneself. Where the app's own sending does
/// the same, both must leave the same. Needs `cargo build --examples` in
/// packages/vartalap_core/rust.
library vartalap.services.rust_send_test;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:vartalap_store/vartalap_store.dart';
import 'package:vartalap_sync/vartalap_sync.dart';

import 'two_phones.dart';

const alice = '0a11ce001', bob = '0b0b00002', carol = '0ca201004';
final dm = dmChannelId(alice, bob);

void main() {
  sqfliteFfiInit();
  final skip = File(kWake).existsSync() || Platform.environment['CI'] == 'true'
      ? null
      : 'cargo build --examples in packages/vartalap_core/rust';

  late Directory dir;
  late FakeClock clock;
  late Server server;
  final phones = <Phone>[];
  Future<Phone> phone(String user, int n) async {
    final it = await Phone.on(
        dir,
        user,
        '0190aaaa-0000-4000-8000-${n.toRadixString(16).padLeft(12, '0')}',
        clock);
    phones.add(it);
    server.devices[user] = it.device;
    return it;
  }

  Future<void> groupOf(List<Phone> members, {List<String> and = const []}) async {
    final all = [for (final p in members) p.user, ...and];
    server.groups[kGroup] = {
      'name': 'Trip',
      'members': all,
      'roles': {all.first: 'owner'},
      'created_at': 1,
    };
    for (final p in members) {
      await p.group(all);
    }
  }

  late Phone a, b;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('rust_send');
    clock = FakeClock(kStart);
    server = Server(clock);
    published.clear();
    a = await phone(alice, 1);
    b = await phone(bob, 2);
    await a.dm(bob);
    await b.dm(alice);
  });
  tearDown(() async {
    for (final p in phones) {
      await p.close();
    }
    phones.clear();
    await dir.delete(recursive: true);
  });

  Future<Wake> send(Phone phone) => phone.wakeRust(server, job: 'send');

  Future<List<String?>> texts(Phone phone, String channel) async => [
        for (final m
            in (await phone.store.fetchChannelMessages(channel)).reversed)
          m.body
      ];

  Future<Map<String, Object?>> op(Phone phone) async =>
      (await phone.rows('outbound_ops')).single;

  test('a first message: their keys are asked for, once', () async {
    await a.write(dm, 'hello');
    await a.write(dm, 'again');
    final wake = await sameWake(a, server, job: 'send');
    expect((wake.app, wake.later), (null, null));
    await b.wakeRust(server);
    expect(await texts(b, dm), ['hello', 'again']);

    final asked = server.asked.length;
    await b.write(dm, 'hi'); // on the session theirs began
    expect((await send(b)).app, isNull);
    expect(server.asked.skip(asked).where((r) => r.contains('keys')), isEmpty);
    await a.wakeRust(server);
    expect(await texts(a, dm), contains('hi'));
  }, skip: skip);

  test('a first message to a group, one of it without keys', () async {
    final c = await phone(carol, 3);
    await groupOf([a, b, c], and: ['0da7e0005']);
    await a.write(kGroup, 'hello all');
    final wake = await sameWake(a, server, job: 'send');
    expect((wake.app, wake.later), (null, null));
    for (final p in [b, c]) {
      await p.wakeRust(server);
      expect(await texts(p, kGroup), ['hello all'], reason: p.user);
    }
  }, skip: skip);

  test('a group larger than a request', () async {
    final many = [a, b];
    for (var n = 3; n <= 46; n++) {
      many.add(await phone('0c${n.toString().padLeft(7, '0')}', n));
    }
    await groupOf(many);
    await a.write(kGroup, 'hello all');
    clock.advance(Duration.zero);
    var wake = await send(a);
    expect((wake.app, wake.later), (null, null));
    final posts = [
      for (final r in server.asked)
        if (RegExp(r'^POST \d+$').hasMatch(r)) int.parse(r.substring(5))
    ];
    expect(posts, [20, 20, 6], reason: '45 keys, and the message with the last');
    for (final p in [b, many[24], many.last]) {
      await p.wakeRust(server);
      expect(await texts(p, kGroup), ['hello all'], reason: p.user);
    }
    final asked = server.asked.length;
    await a.write(kGroup, 'and more');
    wake = await send(a);
    expect(server.asked.skip(asked), ['POST 1'], reason: 'all have the key');
  }, skip: skip, timeout: const Timeout(Duration(minutes: 2)));

  test('no keys, or no answer about them: it tries again', () async {
    published.remove(bob);
    server.devices.remove(bob);
    await a.write(dm, 'hello');
    var wake = await send(a);
    expect((wake.app, wake.later == null), (null, false));
    expect((await op(a))['last_error'], 'seal_failed:no_keys');

    for (final fault in [Fault.lost, Fault.broken, Fault.nonsense]) {
      clock.advance(const Duration(hours: 1));
      server.faults.addAll([for (var i = 0; i < 9; i++) fault]);
      wake = await send(a);
      expect((wake.app, wake.later == null), (null, false), reason: '$fault');
      expect((await op(a))['last_error'], 'seal_failed:no_answer');
      server.faults.clear();
    }
    clock.advance(const Duration(hours: 1));
    server.faults.add(Fault.signedOut);
    expect((await send(a)).app, contains('401'), reason: 'the app signs in again');

    server.devices[bob] = b.device;
    published[bob] = (b.device, (await b.upload()));
    clock.advance(const Duration(hours: 1));
    expect((await send(a)).later, isNull);
    await b.wakeRust(server);
    expect(await texts(b, dm), ['hello']);
  }, skip: skip);

  test('given up after ten tries, or two days', () async {
    await a.write(dm, 'hello');
    for (var i = 1; i <= 12; i++) {
      server.faults.addAll([for (var i = 0; i < 9; i++) Fault.lost]);
      await send(a);
      server.faults.clear();
      clock.advance(const Duration(hours: 1));
    }
    expect((await op(a))['status'], 'dead_letter');
    expect((await op(a))['attempts'], 10);
    final row = (await a.store.fetchChannelMessages(dm)).single;
    expect(row.state, MessageState.rejected);

    await b.write(dm, 'old');
    clock.advance(const Duration(hours: 49));
    server.faults.addAll([for (var i = 0; i < 9; i++) Fault.lost]);
    await send(b);
    server.faults.clear();
    expect((await op(b))['status'], 'dead_letter');
    expect((await send(b)).later, isNull, reason: 'it holds nothing up');
  }, skip: skip);

  test('what the server refuses is undone as the app undoes it', () async {
    await a.write(dm, 'first');
    await a.wakeDart(server);
    await b.wakeDart(server);
    final chat = a.chat;
    Future<void> refused(Future<void> Function() act) async {
      await act();
      server.faults.add(Fault.refused);
      final wake = await sameWake(a, server, job: 'send');
      expect((wake.app, wake.later), (null, null));
      server.faults.clear();
      await a.store.db.delete('outbound_ops');
      clock.advance(const Duration(minutes: 1));
    }

    Future<MessageRow> first() async =>
        (await a.store.fetchChannelMessages(dm)).lastWhere((m) => !m.tombstoned);
    final id = (await first()).messageId;
    await refused(() => a.write(dm, 'no'));
    Future<void> edit(String body) => chat.editMessage(
        channelId: dm, messageId: id, newBody: body);
    await refused(() => edit('second'));
    expect(((await first()).body, (await first()).isEdited), ('first', false));
    await edit('third');
    await a.wakeDart(server);
    await refused(() => edit('fourth'));
    expect(((await first()).body, (await first()).isEdited), ('third', true));
    await refused(() => chat.reactToMessage(
        channelId: dm, messageId: id, userId: alice, emoji: '👍', add: true));
    await refused(() async {
      await chat.deleteMessage(messageId: id);
      await chat.commitDelete(channelId: dm, messageId: id);
    });
    expect((await first()).body, 'third', reason: 'the delete did not happen');
  }, skip: skip);

  test('a note to oneself stays here and is read', () async {
    final notes = dmChannelId(alice, alice);
    await a.store.insertChannel(
        channelId: notes, kind: 'one_to_one', ownerUserId: alice, createdAt: 1);
    await a.store.insertChannelMember(
        channelId: notes, userId: alice, role: 'owner', joinedAt: 1);
    await a.write(notes, 'milk');
    final asked = server.asked.length;
    final wake = await sameWake(a, server, job: 'send');
    expect((wake.app, wake.later), (null, null));
    expect(server.asked.length, asked);
    expect((await a.store.fetchChannelMessages(notes)).single.state,
        MessageState.read);
  }, skip: skip);

  test('a chat whose id is not ours with them is refused here', () async {
    final wrong = dmChannelId(alice, carol);
    await a.store.insertChannel(
        channelId: wrong, kind: 'one_to_one', ownerUserId: alice, createdAt: 1);
    for (final user in [alice, bob]) {
      await a.store.insertChannelMember(
          channelId: wrong, userId: user, role: 'member', joinedAt: 1);
    }
    await a.write(wrong, 'for whom?');
    final wake = await sameWake(a, server, job: 'send');
    expect((wake.app, wake.later), (null, null));
    expect((await op(a))['status'], 'rejected');
    expect(server.timeline[bob], isNull);
  }, skip: skip);
}
