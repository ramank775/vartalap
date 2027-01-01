/// Mark as read and Reply on a notification of a closed app, by the Rust core
/// (packages/vartalap_core/rust/vartalap/src/act.rs) and by the app's own parts:
/// both must leave the same database, tell the server the same and show the
/// same. Needs `cargo build --examples` in packages/vartalap_core/rust.
library vartalap.services.rust_act_test;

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
  late Phone a, b, c;
  late Server server;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('rust_act');
    clock = FakeClock(kStart);
    Future<Phone> phone(String user, String last) =>
        Phone.on(dir, user, '0190aaaa-0000-4000-8000-00000000000$last', clock);
    (a, b, c) = (
      await phone(alice, 'a'),
      await phone(bob, 'b'),
      await phone(carol, 'c')
    );
    const all = [alice, bob, carol];
    server = Server(clock)
      ..devices.addAll({alice: a.device, bob: b.device, carol: c.device})
      ..groups[kGroup] = {
        'name': 'Trip',
        'members': all,
        'roles': {alice: 'owner'},
        'created_at': 1,
      };
    for (final phone in [a, b, c]) {
      await phone.group(all);
      for (final other in all) {
        if (other != phone.user) await phone.dm(other);
      }
    }
  });
  tearDown(() async {
    for (final phone in [a, b, c]) {
      await phone.close();
    }
    await dir.delete(recursive: true);
  });

  /// [from] says something in [channel], and it is on [b]'s phone, unread.
  Future<String> said(Phone from, String channel, String text) async {
    final id = await from.write(channel, text);
    await from.wakeDart(server);
    await b.wakeDart(server);
    return id;
  }

  Future<int> unread(Phone phone, String channel) async =>
      (await phone.store.fetchChannel(channel))!.unreadCount;

  Future<List<String?>> texts(Phone phone, String channel) async => [
        for (final m in (await phone.store.fetchChannelMessages(channel)).reversed)
          m.body
      ];

  test('Mark as read: the chat is read, its author told so', () async {
    final first = await said(a, dm, 'one');
    await said(a, dm, 'two');
    expect(await unread(b, dm), 2);
    final wake = await sameWake(b, server, channel: dm);
    expect((wake.app, wake.later), (null, null));
    expect(wake.shown.acted, [
      {'read': dm}
    ]);
    expect(await unread(b, dm), 0);
    await a.wakeRust(server);
    expect((await a.store.fetchMessage(first))!.state, MessageState.read);

    final again = await sameWake(b, server, channel: dm);
    expect((again.app, again.later), (null, null), reason: 'a second tap');
  }, skip: skip);

  test('Mark as read with read receipts off says delivered only', () async {
    final id = await said(a, dm, 'hello');
    await sameWake(b, server, channel: dm, readReceipts: false);
    await a.wakeRust(server);
    expect((await a.store.fetchMessage(id))!.state, MessageState.delivered);
  }, skip: skip);

  test('Mark as read in a group tells each author', () async {
    final fromA = await said(a, kGroup, 'who comes?');
    final fromC = await said(c, kGroup, 'me');
    await sameWake(b, server, channel: kGroup);
    expect(await unread(b, kGroup), 0);
    await a.wakeRust(server);
    await c.wakeRust(server);
    for (final (phone, id) in [(a, fromA), (c, fromC)]) {
      final info = await phone.store.db.query('receipt_marks',
          where: "channel_id = ? AND user_id = '$bob' AND read = 1",
          whereArgs: [kGroup]);
      expect(info, isNotEmpty, reason: '${phone.user} $id');
    }
  }, skip: skip);

  test('Reply: stored, sent, shown a moment, and the chat is read', () async {
    final asked = await said(a, dm, 'are you there?');
    final wake = await sameWake(b, server, channel: dm, reply: '  yes, here ✓ \n');
    expect((wake.app, wake.later), (null, null));
    final shown = wake.shown.acted.single as Map;
    expect(shown['reply'], 'yes, here ✓');
    expect((shown['chat'] as Map)['lines'], hasLength(1));
    expect(await unread(b, dm), 0);
    await a.wakeRust(server);
    expect(await texts(a, dm), ['are you there?', 'yes, here ✓']);
    expect((await a.store.fetchMessage(asked))!.state, MessageState.read);
    await b.wakeRust(server);
    final own = (await b.store.fetchChannelMessages(dm)).first;
    expect(own.state, MessageState.delivered);
  }, skip: skip);

  test('Reply to a group', () async {
    await said(a, kGroup, 'who comes?');
    await said(c, kGroup, 'me');
    final wake = await sameWake(b, server, channel: kGroup, reply: 'me too');
    expect((wake.app, wake.later), (null, null));
    for (final phone in [a, c]) {
      await phone.wakeRust(server);
      expect((await texts(phone, kGroup)).last, 'me too');
    }
  }, skip: skip);

  test('an empty reply does nothing', () async {
    await said(a, dm, 'hello');
    final wake = await sameWake(b, server, channel: dm, reply: ' \n ');
    expect(wake.shown.acted, isEmpty);
    expect(await unread(b, dm), 1);
  }, skip: skip);

  test('a reply the chat would not allow says why, and nothing is sent',
      () async {
    await said(a, dm, 'hello');
    await said(a, kGroup, 'hello all');
    final db = b.store.db;
    Future<void> link({int connected = 0, int blocked = 0}) => db.insert(
        'connections',
        {'user_id': alice, 'connected': connected, 'blocked': blocked},
        conflictAlgorithm: ConflictAlgorithm.replace);
    Future<void> invite(String from, String to, {String? channel}) =>
        db.insert('invites', {
          'channel_id': channel ?? dm,
          'from_user': from,
          'to_user': to,
          'created_at': 1,
        });
    Future<String?> why(String channel) async {
      final before = server.timeline[alice]?.length;
      final wake = await sameWake(b, server, channel: channel, reply: 'hi');
      expect((wake.app, wake.later), (null, null));
      final refused = (wake.shown.acted.single as Map)['why'] as String?;
      if (refused != null) {
        expect(server.timeline[alice]?.length, before, reason: refused);
        expect(await unread(b, channel), 1, reason: refused);
      }
      return refused;
    }

    await link(blocked: 1, connected: 1);
    final name = (await b.store.fetchChannel(dm))!.title;
    expect(await why(dm), 'Not sent. You blocked $name.');
    await link();
    // without the server's list nobody knows who is connected
    await db.insert('connections', {'user_id': ''});
    expect(await why(dm), contains('invite only'));
    await invite(alice, bob, channel: kGroup);
    expect(await why(dm), contains('invite only'),
        reason: "a group's invite is not a chat's");
    await invite(bob, alice);
    expect(await why(dm), contains('You can chat once'));
    await db.delete('invites', where: 'to_user = ?', whereArgs: [alice]);
    await invite(alice, bob);
    expect(await why(dm), contains('wants to chat with you'));

    await db.update('channel_members', {'removed_at': 5},
        where: 'channel_id = ? AND user_id = ?', whereArgs: [kGroup, bob]);
    expect(await why(kGroup), contains('no longer a member'));

    await link(connected: 1);
    expect(await why(dm), isNull, reason: 'connected again: it goes');
  }, skip: skip);

  test('a chat that is gone: nothing to do', () async {
    final wake = await b.wakeRust(server, channel: 'gone', reply: 'hi');
    expect((wake.app, wake.later, wake.shown.acted.length), (null, null, 0));
  }, skip: skip);

  test('no network: kept, shown, and sent later just once', () async {
    await said(a, dm, 'hello');
    server.faults.addAll([for (var i = 0; i < 40; i++) Fault.lost]);
    final wake = await b.wakeRust(server, channel: dm, reply: 'hi');
    expect(wake.app, isNull, reason: 'the app must not do it again');
    expect(wake.later, isNotNull);
    expect((wake.shown.acted.single as Map)['reply'], 'hi');
    expect(await unread(b, dm), 0);
    server.faults.clear();
    clock.advance(const Duration(minutes: 10));
    await b.wakeRust(server);
    await a.wakeRust(server);
    expect(await texts(a, dm), ['hello', 'hi']);
  }, skip: skip);

  test('killed at any point, the reply arrives once or was never taken',
      () async {
    await said(a, dm, 'hello');
    for (var at = 0; at < 4; at++) {
      await b.wakeRust(server, channel: dm, reply: 'reply $at', killedAt: at);
      clock.advance(const Duration(minutes: 1));
    }
    await b.wakeDart(server);
    await a.wakeRust(server);
    await b.wakeRust(server);
    final came = await texts(a, dm);
    expect(came.toSet().length, came.length, reason: '$came');
    expect(came, await texts(b, dm));
    // the first was killed before it was shown: stored by then, so it goes
    expect(came, containsAll(['hello', 'reply 0', 'reply 3']));
    expect(await b.rows('outbound_ops'), isEmpty);
  }, skip: skip);
}
