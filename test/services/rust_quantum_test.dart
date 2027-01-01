/// The new, quantum-safe encryption between apps (SYNC_PROTOCOL §6a.9, decisions
/// 396 and 400): who speaks it, and how a chat and a group move to it and back.
/// Needs `cargo build --examples` in packages/vartalap_core/rust.
library vartalap.services.rust_quantum_test;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:vartalap_proto/vartalap_proto.dart' as pb;
import 'package:vartalap_store/vartalap_store.dart';
import 'package:vartalap_sync/vartalap_sync.dart';
// ignore: implementation_imports
import 'package:vartalap_transport/src/wire.dart' show inboundOrNull;
import 'package:vartalap_transport/vartalap_transport.dart';

import '../core_process.dart';
import 'rust_app_test.dart' show OpenApp;
import 'two_phones.dart';

const alice = '0a11ce001', bob = '0b0b00002', carol = '0ca401003';
final dm = dmChannelId(alice, bob);

/// What an op is sealed as (the third byte): 1 to 3 in the old encryption, 7 to 9
/// in the new one, 5 asks for one again.
const first = 1, next = 2, group = 3, ask = 5, newFirst = 7, newNext = 8;
const newGroup = 9;

void main() {
  sqfliteFfiInit();

  late Directory dir;
  late FakeClock clock;
  late Server server;
  final apps = <OpenApp>[];
  final phones = <Phone>[];

  Future<Phone> phone(String user, int n) async {
    final it = await Phone.on(
        dir, user, '0190aaaa-0000-4000-8000-00000000000$n', clock);
    phones.add(it);
    server.devices[user] = it.device;
    return it;
  }

  late Phone a, b;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('rust_quantum');
    clock = FakeClock(kStart);
    published.clear();
    server = Server(clock);
    a = await phone(alice, 1);
    b = await phone(bob, 2);
    await a.dm(bob);
    await b.dm(alice);
  });
  tearDown(() async {
    for (final app in apps) {
      await app.close();
    }
    for (final phone in phones) {
      await phone.close();
    }
    apps.clear();
    phones.clear();
    await dir.delete(recursive: true);
  });

  /// Opens [phone]'s app. With [updated] it publishes what the core has for it,
  /// the quantum-safe key too; without, it keeps what Dart did.
  Future<OpenApp> open(Phone phone,
      {bool updated = true, bool rust = true}) async {
    final app = await OpenApp.start(phone, server, rust: rust);
    apps.add(app);
    if (updated) await update(app);
    return app;
  }

  /// Everything there is goes back and forth, until nothing more does.
  Future<void> settle() async {
    int ops() => server.timeline.values.fold(0, (all, t) => all + t.length);
    for (var last = -1; last != ops();) {
      last = ops();
      clock.advance(const Duration(milliseconds: 1));
      for (final app in apps) {
        await app.pull();
        app.scheduler.tickSoon();
        await app.allSent();
      }
    }
    // an answer to a question for keys
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }

  /// The kinds of what [to] got since the last time.
  final seen = <String, int>{};
  List<int> kindsTo(String to) {
    final all = server.timeline[to] ?? const <pb.Envelope>[];
    final since = seen[to] ?? 0;
    seen[to] = all.length;
    return [for (final env in all.skip(since)) env.payload[2]];
  }

  Future<List<int>> say(Phone from, String channel, String text) async {
    kindsTo(alice);
    kindsTo(bob);
    kindsTo(carol);
    await from.write(channel, text);
    await settle();
    return [alice, bob, carol]
        .where((user) => user != from.user)
        .expand(kindsTo)
        .toList();
  }

  Future<List<String?>> texts(Phone phone, [String? channel]) async => [
        for (final m in (await phone.store.fetchChannelMessages(channel ?? dm))
            .reversed)
          m.body
      ];
  Future<int> waiting(Phone phone) async => (await phone.rows('messages'))
      .where((m) => m['content_type'] == kUndecryptedType)
      .length;
  List<String> keyQuestions() =>
      [...server.asked.where((q) => q.contains('/keys/'))];

  for (final old in [false, true]) {
    test('two updated phones speak it from the first word, '
        '${old ? 'with a server from before' : 'after one question'}', () async {
      server.old = old;
      await open(a);
      await open(b);
      expect(await say(a, dm, 'hi'), [newFirst]);
      expect(keyQuestions(), [
        'POST /v3.0/keys/$bob/claim',
        if (old) ...[
          'GET /v3.0/keys/$bob?quantum=true',
          'POST /v3.0/keys/$bob/claim',
        ],
      ]);
      expect(await say(b, dm, 'hi too'), [newNext]);
      expect(await say(a, dm, 'so'), [newNext]);
      expect(await texts(a), ['hi', 'hi too', 'so']);
      expect(await texts(b), await texts(a));
    }, skip: skipCore);
  }

  test('a chat moves over by itself once both are updated, and keeps its code',
      () async {
    final appA = await open(a, updated: false);
    final appB = await open(b, updated: false);
    expect(await say(a, dm, '1'), [first]);
    expect(await say(b, dm, '2'), [next]);
    await update(appB);
    expect(await say(b, dm, '3'), [next], reason: 'a cannot yet');
    expect(await say(a, dm, '4'), [next]);
    await update(appA);
    server.asked.clear();
    // its next word says so, and b claims its keys
    expect(await say(a, dm, '5'), [next]);
    expect(keyQuestions(), ['POST /v3.0/keys/$alice/claim']);
    expect(await say(b, dm, '6'), [newFirst]);
    expect(await say(a, dm, '7'), [newNext]);
    expect(await say(b, dm, '8'), [newNext]);
    expect(keyQuestions(), hasLength(1));
    for (final phone in [a, b]) {
      expect(await texts(phone), [for (var i = 1; i <= 8; i++) '$i']);
      expect(await phone.held('identity_pin'), hasLength(1));
      expect((await phone.rows('messages')).length, 8,
          reason: 'no line of a new security code');
    }
  }, skip: skipCore);

  test('someone who hears only, and answers with receipts, moves over too',
      () async {
    final appA = await open(a, updated: false);
    final appB = await open(b, updated: false);
    await say(a, dm, '1');
    await say(b, dm, '2');
    await update(appA);
    await update(appB);
    // nothing to send, and the question is asked all the same
    server.asked.clear();
    await a.write(dm, '3');
    appA.scheduler.tickSoon();
    await appA.allSent();
    await appB.pull();
    await appB.until(() => keyQuestions().isNotEmpty, 'the question');
    expect(keyQuestions(), ['POST /v3.0/keys/$alice/claim']);
  }, skip: skipCore);

  test('a server that hides the key: the old one goes on, and it is asked once',
      () async {
    final appA = await open(a, updated: false);
    final appB = await open(b, updated: false);
    await say(a, dm, '1');
    await say(b, dm, '2');
    await update(appA);
    await update(appB);
    for (final (_, keys) in published.values) {
      keys['quantumPreKey'] = null;
    }
    server.asked.clear();
    for (var i = 3; i < 9; i++) {
      expect(await say(i.isOdd ? a : b, dm, '$i'), [next]);
    }
    expect(keyQuestions(), hasLength(2), reason: 'by each, once');
    expect(await texts(b), [for (var i = 1; i < 9; i++) '$i']);
  }, skip: skipCore);

  test('a phone that goes back to Dart reads what comes, and is written to in '
      'the old one', () async {
    await open(a);
    final appB = await open(b);
    await say(a, dm, '1');
    await say(b, dm, '2');
    await a.write(dm, 'on its way');
    apps.first.scheduler.tickSoon();
    await apps.first.allSent();
    apps.remove(appB);
    await appB.close();
    // the core does not open any more: Dart publishes, without that key
    published[bob] = (b.device, await b.upload());
    await open(b, rust: false, updated: false);
    await settle();
    expect(await texts(b), ['1', '2', 'on its way']);
    expect(await say(a, dm, '4'), [first], reason: 'not answered yet');
    expect(await say(b, dm, '5'), [next]);
    expect(await texts(a), ['1', '2', 'on its way', '4', '5']);
    // and forward again
    final back = apps.last;
    apps.remove(back);
    await back.close();
    await open(b);
    await say(b, dm, '6');
    await say(a, dm, '7');
    expect(await say(b, dm, '8'), [newNext]);
    expect(await texts(a), await texts(b));
  }, skip: skipCore);

  test('a push to a closed app: read, told delivered, answered from the '
      'notification', () async {
    server.groups[kGroup] = {
      'name': 'Trip',
      'members': [alice, bob],
      'roles': {alice: 'owner'},
      'created_at': 1,
    };
    await a.group([alice, bob]);
    await b.group([alice, bob]);
    for (final phone in [a, b]) {
      await open(phone);
      await apps.removeLast().close();
    }
    for (final (n, channel, kinds) in [
      (1, dm, [newFirst]),
      (2, dm, [newNext]),
      // the group's key goes ahead of its first message
      (3, kGroup, [newNext, newGroup]),
      (4, kGroup, [newGroup]),
    ]) {
      kindsTo(bob);
      final id = await a.write(channel, '$n');
      expect((await a.wakeRust(server)).app, isNull);
      expect(kindsTo(bob), kinds, reason: '$n');
      final wake = await b.wakeRust(server);
      expect((wake.app, wake.later), (null, null));
      expect((await a.wakeRust(server)).app, isNull);
      expect((await a.store.fetchMessage(id))!.state, MessageState.delivered);
    }
    expect(await texts(b), ['1', '2']);
    expect(await texts(b, kGroup), ['3', '4']);
    expect(keyQuestions(), hasLength(1));
  }, skip: skipCore);

  test('a group moves when the last phone in it has, and back for an old one',
      () async {
    final c = await phone(carol, 3);
    Future<void> members(List<String> all) async {
      server.groups[kGroup] = {
        'name': 'Trip',
        'members': all,
        'roles': {alice: 'owner'},
        'created_at': 1,
      };
      for (final p in [a, b, c]) {
        if (await p.store.fetchChannel(kGroup) == null) {
          await p.group(all);
          continue;
        }
        await p.store.db.delete('channel_members',
            where: 'channel_id = ?', whereArgs: [kGroup]);
        for (final member in all) {
          await p.store.insertChannelMember(
              channelId: kGroup, userId: member, role: 'member', joinedAt: 1);
        }
      }
    }

    for (final (p, others) in [
      (a, [carol]),
      (b, [carol]),
      (c, [alice, bob]),
    ]) {
      for (final other in others) {
        await p.dm(other);
      }
    }
    await members([alice, bob, carol]);
    await open(a);
    await open(b);
    final appC = await open(c, updated: false);
    List<int> inGroup(List<int> kinds) =>
        [...kinds.where((k) => k == group || k == newGroup)];
    expect(inGroup(await say(a, kGroup, '1')), [group, group]);
    expect(inGroup(await say(b, kGroup, '2')), [group, group]);
    expect(inGroup(await say(c, kGroup, '3')), [group, group]);
    await update(appC);
    // everyone hears from everyone that they can: with 1:1 words here, with
    // receipts in an app
    for (var round = 0; round < 2; round++) {
      for (final (from, to) in [(a, carol), (b, carol), (c, alice), (c, bob)]) {
        await say(from, dmChannelId(from.user, to), 'x');
      }
    }
    expect(inGroup(await say(a, kGroup, '4')), [newGroup, newGroup]);
    expect(inGroup(await say(b, kGroup, '5')), [newGroup, newGroup]);
    expect(inGroup(await say(c, kGroup, '6')), [newGroup, newGroup]);
    expect(await say(a, kGroup, '7'), [newGroup, newGroup],
        reason: 'the key goes out once');
    for (final p in [a, b, c]) {
      expect(await texts(p, kGroup), [for (var i = 1; i < 8; i++) '$i']);
    }

    // dave joins: he alone is handed the key, after one question
    final d = await phone('0da7e0005', 4);
    await d.group([alice, bob, carol, d.user]);
    await d.dm(alice);
    final appD = await open(d);
    Future<List<int>> withDave(String text) async {
      kindsTo(d.user);
      server.asked.clear();
      return [...await say(a, kGroup, text), ...kindsTo(d.user)];
    }

    for (final p in [a, b, c]) {
      await p.store.insertChannelMember(
          channelId: kGroup, userId: d.user, role: 'member', joinedAt: 1);
    }
    (server.groups[kGroup]!['members'] as List).add(d.user);
    expect(await withDave('8'), [newGroup, newGroup, newFirst, newGroup]);
    expect(keyQuestions(), ['POST /v3.0/keys/${d.user}/claim']);
    expect(await texts(d, kGroup), ['8']);
    await appD.close();
    apps.remove(appD);

    // c leaves: what follows is on another key
    await members([alice, bob]);
    await a.write(kGroup, 'without c');
    await settle();
    final sealed = server.timeline[bob]!.last;
    server.deliver(carol, sealed);
    await appC.pull();
    expect(await texts(b, kGroup), contains('without c'));
    expect(await texts(c, kGroup), isNot(contains('without c')));

    // and comes back with an old app
    apps.remove(appC);
    await appC.close();
    await c.lose('signal_session');
    await c.lose('quantum_prekey');
    published[carol] = (c.device, await c.upload());
    await members([alice, bob, carol]);
    await open(c, rust: false, updated: false);
    await a.write(kGroup, 'all again');
    await settle();
    await a.write(kGroup, 'really');
    await settle();
    expect(await texts(c, kGroup), containsAll(['all again', 'really']));
    expect(inGroup(await say(b, kGroup, 'me too')), isNotEmpty);
    expect(await texts(c, kGroup), contains('me too'));
    expect(await waiting(c), lessThanOrEqualTo(1), reason: 'the one it may not');
  }, skip: skipCore);

  test('someone without any keys does not keep a group on the old one',
      () async {
    const gone = '0da7e0005';
    server.groups[kGroup] = {
      'name': 'Trip',
      'members': [alice, bob, gone],
      'roles': {alice: 'owner'},
      'created_at': 1,
    };
    await a.group([alice, bob, gone]);
    await b.group([alice, bob, gone]);
    await open(a);
    await open(b);
    expect(await say(a, kGroup, '1'), [newFirst, newGroup]);
    expect(await say(b, kGroup, '2'), [newNext, newGroup]);
    expect(await say(a, kGroup, '3'), [newGroup]);
    expect(await texts(b, kGroup), ['1', '2', '3']);
  }, skip: skipCore);

  test('45 that do not open, each way: all come back', () async {
    await open(a);
    await open(b);
    await say(a, dm, 'hi');
    await say(b, dm, 'hi too');
    final then = [await a.rows('e2ee_records'), await b.rows('e2ee_records')];
    for (var i = 0; i < 6; i++) {
      await say(i.isEven ? a : b, dm, 'more $i');
    }
    for (var i = 0; i < 45; i++) {
      clock.advance(const Duration(milliseconds: 1));
      await a.write(dm, 'from a $i');
      await b.write(dm, 'from b $i');
    }
    for (final app in apps) {
      app.scheduler.tickSoon();
      await app.allSent();
    }
    clock.advance(const Duration(milliseconds: 1));
    for (final (phone, rows) in [(a, then[0]), (b, then[1])]) {
      await phone.store.db.transaction((t) async {
        await t.delete('e2ee_records', where: "namespace != 'sent'");
        for (final row in rows) {
          if (row['namespace'] != 'sent') await t.insert('e2ee_records', row);
        }
      });
    }
    await settle();
    for (final phone in [a, b]) {
      expect(await waiting(phone), 0);
      expect(
          await texts(phone),
          containsAll([
            for (var i = 0; i < 45; i++) ...['from a $i', 'from b $i']
          ]));
    }
  }, skip: skipCore);

  final seeds = int.parse(Platform.environment['RUST_SEEDS'] ?? '4');
  for (var seed = 0; seed < seeds; seed++) {
    test('ops late, twice, damaged and out of order, seed $seed', () async {
      final random = Random(seed);
      bool once(int inHowMany) => random.nextInt(inHowMany) == 0;
      await open(a, updated: !once(3));
      await open(b, updated: !once(3));
      final taken = {alice: 0, bob: 0};
      final late = {alice: <InboundEnvelope>[], bob: <InboundEnvelope>[]};
      final said = <String>{};
      for (var turn = 0; turn < 60; turn++) {
        clock.advance(Duration(milliseconds: 1 + random.nextInt(3000)));
        final app = apps[random.nextInt(2)];
        for (var n = random.nextInt(4); n > 0; n--) {
          said.add('${app.phone.user} $turn $n');
          await app.phone.write(dm, '${app.phone.user} $turn $n');
        }
        app.scheduler.tickSoon();
        await app.allSent();
        if (once(20)) await update(app);
        final user = app.phone.user;
        final all = server.timeline[user] ?? const <pb.Envelope>[];
        final held = late[user]!
          ..addAll(all.skip(taken[user]!).map((e) => inboundOrNull(e)!));
        taken[user] = all.length;
        if (once(4)) held.shuffle(random);
        final now = held.take(random.nextInt(held.length + 1)).toList();
        held.removeRange(0, now.length);
        await app.take([
          for (final op in now) ...[
            if (once(12) && op.payload[2] != ask)
              op.withPayload([...op.payload]..last ^= 4)
            else
              op,
            if (once(6)) op,
          ]
        ]);
      }
      // the rest comes as the server has it
      for (final app in apps) {
        await app.take(late[app.phone.user]!);
      }
      await settle();
      await settle();
      for (final phone in [a, b]) {
        expect(await waiting(phone), 0, reason: phone.user);
        expect((await texts(phone)).toSet(), said);
      }
    }, skip: skipCore, timeout: const Timeout(Duration(minutes: 2)));
  }
}

/// [app]'s phone publishes what its core has for it (`AppServices.publishKeys`).
Future<void> update(OpenApp app) async {
  final said = await app.core!.ask({
    'keys': {'now': app.phone.clock.nowMs(), 'more': false}
  });
  published[app.phone.user] = (
    app.phone.device,
    jsonDecode(jsonEncode(said['upload'])) as Map<String, dynamic>
  );
}
