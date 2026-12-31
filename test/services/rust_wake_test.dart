/// A push that finds the app closed, by the Rust core
/// (packages/vartalap_core/rust/core/src/wake.rs) and by the app's own parts:
/// both must leave the same database, tell the server the same and show the
/// same. Needs `cargo build --examples` in packages/vartalap_core/rust.
library vartalap.services.rust_wake_test;

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:vartalap_store/vartalap_store.dart';
import 'package:vartalap_sync/vartalap_sync.dart';

import 'two_phones.dart';

const alice = '0a11ce001', bob = '0b0b00002';
final dm = dmChannelId(alice, bob);

void main() {
  sqfliteFfiInit();
  final skip = File(kWake).existsSync() || Platform.environment['CI'] == 'true'
      ? null
      : 'cargo build --examples in packages/vartalap_core/rust';

  late Directory dir;
  late FakeClock clock;
  late Phone a, b;
  late Server server;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('rust_wake');
    clock = FakeClock(kStart);
    a = await Phone.on(
        dir, alice, '0190aaaa-0000-4000-8000-00000000000a', clock);
    b = await Phone.on(dir, bob, '0190aaaa-0000-4000-8000-00000000000b', clock);
    server = Server(clock)
      ..devices.addAll({alice: a.device, bob: b.device})
      ..groups[kGroup] = {
        'name': 'Trip',
        'members': [alice, bob],
        'roles': {alice: 'owner'},
        'created_at': 1,
      }
      ..people.addAll({
        alice: {'username': 'alice', 'displayName': 'Alice A'},
        bob: {'username': 'bob', 'displayName': 'Bob'},
      });
    for (final phone in [a, b]) {
      await phone.group([alice, bob]);
      await phone.dm(phone == a ? bob : alice);
    }
  });
  tearDown(() async {
    await a.close();
    await b.close();
    await dir.delete(recursive: true);
  });

  /// Both wake [phone], Rust on a copy of its database and of the server.
  Future<void> same(Phone phone) async {
    final copy = '${phone.path}.wake';
    if (File(copy).existsSync()) File(copy).deleteSync();
    await phone.store.db.execute('VACUUM INTO ?', [copy]);
    final other = Server.copy(server);
    final now = clock.nowMs();
    final wake = await phone.wakeRust(other, path: copy);
    clock.advance(Duration(milliseconds: now - clock.nowMs()));
    final shown = await phone.wakeDart(server);
    if (wake.app != null) {
      // it left the rest to the app: nothing to compare yet
      return;
    }
    final db = await databaseFactoryFfi.openDatabase(copy,
        options: OpenDatabaseOptions(singleInstance: false));
    final got = await Phone.tables(db);
    await db.close();
    expect(rowsApart(got, await Phone.tables(phone.store.db), now), isEmpty,
        reason: 'the database');
    expect(rowsApart(_sent(other), _sent(server), now), isEmpty,
        reason: 'what the server has');
    expect(_words(wake.shown), _words(shown), reason: 'what is shown');
  }

  test('a message to a closed app: stored, told delivered, shown', () async {
    final id = await a.write(dm, 'are you there?');
    await a.wakeDart(server);
    await same(b);
    final wake = await a.wakeRust(server);
    expect(wake.app, isNull);
    expect((await a.store.fetchMessage(id))!.state, MessageState.delivered);
    // one request for the page, one for all receipts
    expect(server.asked.where((r) => r.startsWith('POST')).last, 'POST 1');
  }, skip: skip);

  test('all a notification can say, as the app says it', () async {
    final store = b.store;
    var n = 0;
    Future<void> line(String channel, String from, String? body,
        {String? type, bool attachment = false, int? timerSec}) async {
      n++;
      await store.applyInboundMessage(
        localUserId: bob,
        channelId: channel,
        opId: 'op-$n',
        messageId: 'm-${n.toString().padLeft(3, '0')}',
        senderUserId: from,
        body: body,
        contentType: type,
        attachments: attachment ? Uint8List.fromList([1]) : null,
        forwardSource: null,
        replyToMessageId: null,
        clientTimestampMs: kStart + n,
        serverTimestampMs: kStart + n,
        nowMs: kStart + n,
        timerSec: timerSec,
      );
    }

    Future<void> event(GroupEvent event, {String by = alice}) =>
        store.insertGroupEvent(
            channelId: kGroup,
            messageId: 'e-${++n}',
            actorUserId: by,
            event: event,
            atMs: kStart + n);

    const nobody = '0c0c00003', carol = '0ca201004', dave = '0da7e0005';
    await Directory('${dir.path}/assets').create();
    for (final photo in ['of-alice', 'of-trip']) {
      await File('${dir.path}/assets/$photo').writeAsBytes([1]);
    }
    await store.upsertContact(
        userId: alice,
        username: 'alice',
        displayName: '  Alice \n  A ',
        avatarUrl: 'of-alice#a2V5',
        nowMs: 1);
    await store.upsertContact(
        userId: carol,
        username: 'carol',
        displayName: '@dave',
        contactBookName: 'Carol (work)',
        avatarUrl: 'not-here-yet#a2V5',
        nowMs: 1);
    await store.upsertContact(
        userId: dave, username: 'dave', displayName: '@alice', nowMs: 1);
    await store.db.update('channels', {'name': 'Trip', 'avatar_url': 'of-trip'},
        where: 'channel_id = ?', whereArgs: [kGroup]);

    const said = [
      ('plain ✓ 👩‍👩‍👧', 'text/plain'),
      ('', null),
      (
        'BEGIN:VCARD\r\nVERSION:3.0\r\nN:Rao;Asha;;;\r\n'
            'FN:Asha\\, the\r\n  one\r\nTEL:1\r\nEND:VCARD',
        'text/vcard'
      ),
      ('BEGIN:VCARD\nVERSION:3.0\nTEL:1\nEND:VCARD', 'text/vcard'),
      ('geo:1,2', 'text/x-geo'),
      ('{"until":1}', 'application/x-vartalap-live-location'),
      ('x', 'application/x-vartalap-location-request'),
      ('x', 'application/x-vartalap-live-location-request'),
      (
        '{"albumId":"a","channelId":"c","title":"Goa"}',
        'application/x-vartalap-album'
      ),
      ('{"title":"Goa"}', 'application/x-vartalap-album'),
      ('not json', 'application/x-vartalap-album'),
      (
        'BEGIN:VCALENDAR\r\nSUMMARY:no\r\nBEGIN:VEVENT\r\n'
            'DTSTART;TZID=Asia/Kolkata:20270101T090000\r\n'
            'SUMMARY;LANGUAGE=en:Lunch\\; or\r\n  not\\nyet\r\nEND:VEVENT',
        'text/calendar'
      ),
      ('BEGIN:VEVENT\nSUMMARY:when?\nEND:VEVENT', 'text/calendar'),
      ('BEGIN:VEVENT\nDTSTART:soon\nSUMMARY:x\nEND:VEVENT', 'text/calendar'),
      (null, 'application/x-vartalap-undecrypted'),
      ('', 'application/x-vartalap-secure'),
      ('the code', 'application/x-vartalap-secure'),
      ('a newer kind', 'application/x-of-tomorrow'),
    ];
    for (final (body, type) in said) {
      await line(dm, alice, body, type: type);
    }
    for (final type in [
      'image/jpeg',
      'video/mp4',
      'audio/mpeg',
      'audio/x-vartalap-voice',
      'application/pdf',
      null,
    ]) {
      await line(kGroup, carol, '', type: type, attachment: true);
      await line(kGroup, alice, 'a caption', type: type, attachment: true);
    }
    await line(kGroup, dave, 'my name is taken');
    await line(kGroup, nobody, 'who am I?');
    await line(kGroup, bob, 'my own');
    for (final (kind, users, text) in [
      (GroupEventKind.created, <String>[], 'Trip'),
      (GroupEventKind.added, [bob], null),
      (GroupEventKind.added, [alice], null),
      (GroupEventKind.added, [bob, carol, nobody], null),
      (GroupEventKind.removed, [dave], null),
      (GroupEventKind.left, [carol], null),
      (GroupEventKind.left, <String>[], null),
      (GroupEventKind.renamed, <String>[], 'Trip "2"'),
      (GroupEventKind.photo, <String>[], ''),
      (GroupEventKind.photo, <String>[], 'x'),
      (GroupEventKind.securityCode, [alice], null),
      (GroupEventKind.invited, [dave, bob], null),
      (GroupEventKind.accepted, <String>[], null),
    ]) {
      await event(GroupEvent(kind, users: users, text: text));
    }
    await store.db.update('messages', {'body': '{"k":"of tomorrow"}'},
        where: 'message_id = ?', whereArgs: ['e-$n']);
    await line(kGroup, alice, 'goes in a minute', timerSec: 60);
    await line(kGroup, alice, 'deleted since');
    await store.db.update('messages', {'tombstoned': 1},
        where: 'message_id = ?',
        whereArgs: ['m-${n.toString().padLeft(3, '0')}']);

    final assets = '${dir.path}/assets';
    Future<Object> rust({String shown = '{}'}) async =>
        _words((await b.wakeRust(server, shown: shown, assets: assets)).shown);
    Future<Object> dart({String shown = '{}'}) async =>
        _words(await b.wakeDart(server, shown: shown, assets: assets));

    final got = await rust();
    final texts = [
      for (final chat in (got as Map)['chats'] as List)
        for (final l in chat['lines'] as List) (l as List).first
    ];
    expect(texts, containsAll(['👤 Asha, the one', '📅 Lunch; or not\nyet']));
    expect(texts, hasLength(greaterThan(40)));
    expect(got, await dart());

    // invites, of each kind, then two
    for (final (channel, from, name) in [
      (dm, alice, null),
      (dm, nobody, null),
      ('0190aaaa-bbbb-7ccc-8ddd-eeeeffff0009', carol, 'Hiking'),
      ('0190aaaa-bbbb-7ccc-8ddd-eeeeffff0008', dave, null),
    ]) {
      await store.db.delete('invites');
      await store.db.insert('invites', {
        'channel_id': channel,
        'to_user': bob,
        'from_user': from,
        'name': name,
        'created_at': kStart + 5,
      });
      final got = await rust() as Map;
      expect(got['invites'], isNotNull);
      expect(got, await dart());
    }
    await store.db.insert('invites', {
      'channel_id': dm,
      'to_user': bob,
      'from_user': alice,
      'created_at': kStart + 6,
    });
    expect(await rust(), await dart());

    // seen before: nothing goes up again, but for what is newer
    final seen = jsonEncode({
      dm: '${(kStart + 5).toString().padLeft(15, '0')} m-005',
      kGroup: '${(kStart + 999).toString().padLeft(15, '0')} m-999',
      'invites': (kStart + 6).toString().padLeft(15, '0'),
    });
    final later = await rust(shown: seen) as Map;
    expect([for (final chat in later['chats'] as List) chat['channel']], [dm]);
    expect(later['invites'], isNull);
    expect(later, await dart(shown: seen));

    // muted until later, and until a moment ago
    for (final until in [clock.nowMs() + 1000, clock.nowMs() - 1]) {
      await store.db.update('channels', {'muted_until_ms': until},
          where: 'channel_id = ?', whereArgs: [dm]);
      final got = await rust() as Map;
      expect(got['chats'], hasLength(until > clock.nowMs() ? 1 : 2));
    }
  }, skip: skip);

  final seeds = int.parse(Platform.environment['RUST_SEEDS'] ?? '6');
  for (var seed = 0; seed < seeds; seed++) {
    test('two phones that are only ever woken, seed $seed', () async {
      final random = Random(seed);
      T pick<T>(List<T> from) => from[random.nextInt(from.length)];
      bool once(int inHowMany) => random.nextInt(inHowMany) == 0;
      var alone = 0;

      Future<void> wake(Phone phone) async {
        switch (random.nextInt(4)) {
          case 0:
            await same(phone);
          case 1:
            await phone.wakeDart(server);
          default:
            if (once(3)) server.faults.addAll([pick(Fault.values)]);
            final wake = await phone.wakeRust(server,
                killedAt: once(5) ? random.nextInt(4) : null);
            server.faults.clear();
            if (wake.app == null) {
              alone++;
            } else {
              // a killed one is not followed by anything
              if (wake.app != 'killed') await phone.wakeDart(server);
            }
        }
      }

      for (var turn = 0; turn < 40; turn++) {
        clock.advance(Duration(seconds: 40 + random.nextInt(60)));
        final phone = pick([a, b]);
        final channel = pick([dm, kGroup]);
        final messages = await phone.store.db.query('messages',
            where: 'channel_id = ? AND content_type = ? AND tombstoned = 0 '
                'AND server_timestamp_ms IS NOT NULL',
            whereArgs: [channel, 'text/plain']);
        if (messages.isEmpty || once(2)) {
          await phone.write(channel, 'line $turn');
        } else {
          final m = pick(messages);
          final id = m['message_id'] as String;
          if (m['author_user_id'] == phone.user && once(2)) {
            await phone.chat.editMessage(
                channelId: channel, messageId: id, newBody: 'edited $turn');
          } else {
            await phone.chat.reactToMessage(
                channelId: channel,
                messageId: id,
                userId: phone.user,
                emoji: pick(['x', 'y']),
                add: once(2));
          }
        }
        if (once(2)) await wake(phone);
        if (once(3)) await wake(phone == a ? b : a);
      }
      for (var round = 0; round < 6; round++) {
        clock.advance(const Duration(minutes: 6));
        for (final phone in [a, b]) {
          await phone.wakeDart(server);
        }
      }
      expect(alone, isPositive, reason: 'some wakes need no app');
      await _sameChats(a, b);
    }, skip: skip, timeout: const Timeout(Duration(minutes: 3)));
  }
}

/// What is on each timeline, but for what is chance: op ids and the sealing.
Map<String, List<String>> _sent(Server server) => {
      for (final e in server.timeline.entries)
        e.key: [
          for (final env in e.value)
            '${env.flags} ${env.ttlSec} ${env.peer} ${env.channelId} '
                '${env.payload.take(3).toList()}'
        ]..sort()
    };

/// A notification without what one of the two words otherwise: Rust says when
/// a timed line goes, the app how long that is.
Object _words(Shown shown) => jsonDecode(jsonEncode({
      'chats': [
        for (final chat in shown.chats.cast<Map<String, dynamic>>())
          {
            'channel': chat['channel'],
            'title': chat['title'],
            'group': chat['group'],
            'photo': chat['photo'],
            'timed': chat['timed'] ?? chat['until'] != null,
            'lines': [
              for (final line in chat['lines'] as List)
                (line as List).take(4).toList()
            ],
          }
      ],
      'invites': shown.invites,
      'unexplained': shown.unexplained,
    })) as Object;

/// The same chats on both phones, everything delivered, nothing waiting.
Future<void> _sameChats(Phone a, Phone b) async {
  Future<Set<Object?>> chat(Phone phone) async => {
        for (final row in await phone.rows('messages'))
          '${row['channel_id']} ${row['message_id']} ${row['body']}'
      };
  final (onA, onB) = (await chat(a), await chat(b));
  expect(onA.difference(onB), isEmpty, reason: 'only on the first phone');
  expect(onB.difference(onA), isEmpty, reason: 'only on the second');
  Future<Set<Object?>> reactions(Phone phone) async => {
        for (final row in await phone.rows('reactions'))
          '${row['message_id']} ${row['user_id']} ${row['emoji']}'
      };
  expect(await reactions(b), await reactions(a));
  for (final phone in [a, b]) {
    expect(await phone.rows('outbound_ops'), isEmpty);
    expect(await phone.held('inbox'), isEmpty);
    final own = await phone.store.db.query('messages',
        where: 'author_user_id = ?', whereArgs: [phone.user]);
    expect({for (final row in own) row['message_state']}, {'delivered'});
  }
}
