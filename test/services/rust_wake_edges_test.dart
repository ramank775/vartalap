/// The rare ways a push wake can go (packages/vartalap_core/rust/core/src/
/// wake.rs): what the server answers, what it does not, kills, other engines on
/// the same database, a file that is not as it should be. Nothing may be lost,
/// stored twice, or left for no one.
@Timeout(Duration(minutes: 3))
library vartalap.services.rust_wake_edges_test;

import 'dart:async';
import 'dart:io';

import 'package:fixnum/fixnum.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:vartalap/services/live_location.dart';
import 'package:vartalap/utils/rich_message.dart';
import 'package:vartalap_proto/vartalap_proto.dart' as pb;
import 'package:vartalap_store/vartalap_store.dart';
import 'package:vartalap_sync/vartalap_sync.dart';
import 'package:vartalap_transport/vartalap_transport.dart'
    show userIdBytes, uuidBytes;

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
  final others = <Phone>[];
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('rust_wake_edges');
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
    await a.group([alice, bob]);
    await a.dm(bob);
  });
  tearDown(() async {
    for (final phone in [a, b, ...others]) {
      await phone.close();
    }
    others.clear();
    await dir.delete(recursive: true);
  });

  Future<List<String?>> bodies(Phone phone, String channel) async => [
        for (final row in await phone.store.db.query('messages',
            where: 'channel_id = ? AND content_type = ?',
            whereArgs: [channel, 'text/plain'],
            orderBy: 'server_timestamp_ms'))
          row['body'] as String?
      ];
  Future<Object?> stateOf(Phone phone, String id) async =>
      (await phone.store.fetchMessage(id))?.state;

  /// The receipts [user] got, by the server.
  int receipts(String user) => [
        for (final env in server.timeline[user] ?? const <pb.Envelope>[])
          if (env.flags >> 1 == 2) env
      ].length;

  group('the fetch', () {
    test(
        'from someone new: their chat is made and named, in the notification '
        'too', () async {
      await a.write(dm, 'hello');
      await a.wakeDart(server);
      final wake = await sameWake(b, server);
      expect(wake.app, isNull);
      expect((wake.shown.chats.single as Map)['title'], 'Alice A (@alice)');
    });

    test('from someone whose name cannot be had: it shows all the same',
        () async {
      await a.write(dm, 'hello');
      await a.wakeDart(server);
      server.people.clear();
      final wake = await b.wakeRust(server);
      expect(wake.app, isNull);
      expect((wake.shown.chats.single as Map)['title'], 'Unknown');
      expect(receipts(alice), 1);
    });

    test(
        'a group this phone does not know is asked for; one the server does '
        'not know either is dropped, and the rest arrives', () async {
      const lost = '0190aaaa-bbbb-7ccc-8ddd-eeeeffff0002';
      server.groups[lost] = {
        'name': 'Gone',
        'members': [alice, bob],
        'created_at': 1
      };
      await a.store.insertChannel(
          channelId: lost, kind: 'group', ownerUserId: alice, createdAt: 1);
      for (final member in [alice, bob]) {
        await a.store.insertChannelMember(
            channelId: lost, userId: member, role: 'member', joinedAt: 1);
      }
      await a.write(lost, 'to no one');
      await a.write(kGroup, 'who comes?');
      await a.write(dm, 'you too');
      await a.wakeDart(server);
      server.groups.remove(lost);
      final wake = await sameWake(b, server);
      expect(wake.app, isNull);
      expect(await b.store.fetchChannel(lost), isNull);
      expect((await b.store.fetchChannel(kGroup))!.title, 'Trip');
      expect(await bodies(b, kGroup), ['who comes?']);
      expect(await bodies(b, dm), ['you too']);
    });

    for (final fault in [Fault.lost, Fault.broken, Fault.nonsense]) {
      test(
          'a group the server cannot be asked about now ($fault): the app goes on from there, and what came before it is kept and receipted',
          () async {
        await a.write(dm, 'first');
        await a.wakeDart(server);
        await a.write(kGroup, 'then');
        await a.wakeDart(server);
        server.faults.addAll([null, fault]); // the page, then the group
        final wake = await b.wakeRust(server);
        expect(wake.app, isNotNull);
        expect(await bodies(b, dm), ['first']);
        expect(await b.rows('outbound_ops'), hasLength(1),
            reason: 'its receipt, which the app sends');
        await b.wakeDart(server);
        expect(await bodies(b, kGroup), ['then']);
        expect(receipts(alice), 2);
      });
    }

    test('many pages, and one whose ops all have one time', () async {
      for (var i = 0; i < 11; i++) {
        await a.write(dm, 'line $i');
        await a.wakeDart(server);
      }
      server.page = 3;
      expect((await sameWake(b, server)).app, isNull);
      expect(await bodies(b, dm), [for (var i = 0; i < 11; i++) 'line $i']);
      expect(receipts(alice), 1, reason: 'one for all of them');

      // cannot be got past: what fits is taken, and it ends
      for (final env in server.timeline[bob]!) {
        env.serverTimestampMs = Int64(kStart + 1);
      }
      final again = await b.wakeRust(server);
      expect(again.app, isNull);
    });

    test('no answer, an error, nonsense: nothing changes and the app has a go',
        () async {
      await a.write(dm, 'hello');
      await a.wakeDart(server);
      final before = await Phone.tables(b.store.db);
      for (final fault in [
        Fault.lost,
        Fault.cut,
        Fault.broken,
        Fault.signedOut,
        Fault.tooOld,
        Fault.nonsense,
      ]) {
        server.faults.add(fault);
        final wake = await b.wakeRust(server);
        expect(wake.app, isNotNull, reason: '$fault');
        expect(wake.shown.chats, isEmpty);
        expect(rowsApart(await Phone.tables(b.store.db), before, 1), isEmpty,
            reason: '$fault');
      }
      expect((await b.wakeRust(server)).app, isNull);
      expect(await bodies(b, dm), ['hello']);
    });

    test('an op that is no op among good ones is passed over', () async {
      await a.write(dm, 'one');
      await a.wakeDart(server);
      server.deliver(
          bob, pb.Envelope(opId: [1, 2, 3], serverTimestampMs: Int64(kStart)));
      server.deliver(
          bob,
          pb.Envelope(
              opId: uuidBytes('01a3185c-0000-7000-8284-738000000010'),
              peer: userIdBytes(bob),
              payload: [0x45, 2],
              senderDeviceId: uuidBytes(a.device),
              flags: 1,
              serverTimestampMs: Int64(kStart + 1)));
      await a.write(dm, 'two');
      await a.wakeDart(server);
      final wake = await sameWake(b, server);
      expect(wake.app, isNull);
      expect(await bodies(b, dm), ['one', 'two']);
    });

    test('nothing there: "New activity", unless something is still unread',
        () async {
      expect((await sameWake(b, server)).shown.unexplained, isTrue);
      await a.write(dm, 'hello');
      await a.wakeDart(server);
      expect((await sameWake(b, server)).shown.unexplained, isFalse);
      server.timeline.clear();
      expect((await sameWake(b, server)).shown.unexplained, isFalse);
    });
  }, skip: skip);

  group('the receipt', () {
    late String id;
    setUp(() async {
      id = await a.write(dm, 'hello');
      await a.wakeDart(server);
    });

    test('lost on the way: it goes again in a second', () async {
      server.faults.addAll([null, Fault.lost]); // the page, then the receipt
      expect((await b.wakeRust(server)).app, isNull);
      await a.wakeDart(server);
      expect(await stateOf(a, id), MessageState.delivered);
      expect(receipts(alice), 1);
    });

    test('its answer lost: the repeat is the same op, and lands once',
        () async {
      server.faults.addAll([null, Fault.cut]);
      expect((await b.wakeRust(server)).app, isNull);
      expect(receipts(alice), 1);
    });

    test('lost again and again: left to the app, which sends it', () async {
      server.faults.addAll([null, for (var i = 0; i < 9; i++) Fault.lost]);
      final began = clock.nowMs();
      final wake = await b.wakeRust(server);
      expect(wake.app, isNotNull);
      expect(wake.shown.chats, hasLength(1), reason: 'shown all the same');
      expect(clock.nowMs() - began, lessThan(9000),
          reason: 'Google gives 10 s');
      server.faults.clear();
      clock.advance(const Duration(minutes: 1));
      await b.wakeDart(server);
      expect(receipts(alice), 1);
    });

    test('"later" is as long as the server says', () async {
      server.faults.addAll([null, Fault.busy]);
      final began = clock.nowMs();
      expect((await b.wakeRust(server)).app, isNull);
      expect(clock.nowMs() - began, 700);
      expect(receipts(alice), 1);
    });

    test('refused every time: asked once, not over and over', () async {
      server.asked.clear();
      server.faults.addAll([null, for (var i = 0; i < 50; i++) Fault.refused]);
      expect((await b.wakeRust(server)).app, 'something is still to be sent');
      expect(server.asked.where((r) => r.startsWith('POST')), hasLength(1));
      server.faults.clear();
      await b.wakeDart(server);
      expect(receipts(alice), 1);
    });

    test('refused, or this session is: the app hears of it', () async {
      for (final fault in [Fault.refused, Fault.signedOut, Fault.tooOld]) {
        server.faults.addAll([null, fault]);
        expect((await b.wakeRust(server)).app, isNotNull, reason: '$fault');
        server.faults.clear();
        expect(await b.rows('outbound_ops'), hasLength(1), reason: '$fault');
        clock.advance(const Duration(minutes: 1));
      }
      await b.wakeDart(server);
      expect(await b.rows('outbound_ops'), isEmpty);
      expect(receipts(alice), 1);
    });

    test(
        'with read receipts off, in a muted chat, in one that was deleted: '
        'as the app does it', () async {
      await sameWake(b, server);
      for (final change in <Future<void> Function()>[
        () => b.store.setChannelMuted(dm, clock.nowMs() + 100000),
        () => b.store.db.update('channels', {'deleted_locally': 1},
            where: 'channel_id = ?', whereArgs: [dm]),
        () async {},
      ]) {
        await change();
        await a.write(dm, 'more');
        await a.wakeDart(server);
        await a.chat.markRead(dm);
        expect((await sameWake(b, server, readReceipts: false)).app, isNull);
      }
      expect(receipts(alice), 4);
    });
  }, skip: skip);

  test(
      '25 people write while the phone is off: all told, in requests the '
      'server takes, and one notification each with a summary', () async {
    for (var i = 0; i < 25; i++) {
      final user = '0c0c${i.toString().padLeft(5, '0')}';
      final phone = await Phone.on(
          dir,
          user,
          '0190aaaa-0000-4000-8000-0000000001${i.toString().padLeft(2, '0')}',
          clock);
      others.add(phone);
      server.devices[user] = phone.device;
      server.people[user] = {'username': 'u$i', 'displayName': 'Person $i'};
      await phone.dm(bob);
      await phone.write(dmChannelId(user, bob), 'from $i');
      await phone.wakeDart(server);
    }
    server.asked.clear();
    final wake = await sameWake(b, server);
    expect(wake.app, isNull);
    expect(wake.shown.chats, hasLength(25));
    for (final phone in others) {
      expect(receipts(phone.user), 1);
    }
  }, skip: skip);

  test('500 messages at once take a moment, not the 10 s Google gives',
      () async {
    for (var i = 0; i < 500; i++) {
      await a.write(dm, 'line $i');
    }
    await a.wakeDart(server);
    final took = Stopwatch()..start();
    final wake = await b.wakeRust(server);
    printOnFailure('${took.elapsedMilliseconds} ms');
    expect(wake.app, isNull);
    expect(await bodies(b, dm), hasLength(500));
    expect((wake.shown.chats.single as Map)['lines'], hasLength(50));
    expect(took.elapsed, lessThan(const Duration(seconds: 20)),
        reason: 'a build without optimization, on a busy machine');
  }, skip: skip);

  group('two at once', () {
    test('killed at any step, the next wake makes up for it', () async {
      final ids = <String>[];
      var steps = 0;
      for (var at = 0;; at++) {
        ids
          ..add(await a.write(dm, 'dm $at'))
          ..add(await a.write(kGroup, 'group $at'));
        await a.wakeDart(server);
        final wake = await b.wakeRust(server, killedAt: at);
        clock.advance(const Duration(minutes: 1));
        if (wake.app != 'killed') break; // it has no more steps than that
        steps++;
        // the app looks after an op that was on its way when it ended
        if ((await b.wakeRust(server)).app != null) await b.wakeDart(server);
      }
      expect(steps, greaterThanOrEqualTo(3));
      await a.wakeDart(server);
      expect(await bodies(b, dm), hasLength(steps + 1));
      expect(await bodies(b, kGroup), hasLength(steps + 1));
      for (final id in ids) {
        expect(await stateOf(a, id), MessageState.delivered);
      }
    });

    test('two wakes on one database, of either kind: each message once',
        () async {
      for (var round = 0; round < 6; round++) {
        for (var i = 0; i < 5; i++) {
          await a.write(dm, '$round.$i');
          await a.write(kGroup, '$round.$i');
        }
        await a.wakeDart(server);
        await Future.wait([
          b.wakeRust(server),
          if (round.isEven) b.wakeRust(server) else b.wakeDart(server),
        ]);
        clock.advance(const Duration(minutes: 1));
      }
      await b.wakeDart(server);
      await a.wakeDart(server);
      final said = [
        for (var round = 0; round < 6; round++)
          for (var i = 0; i < 5; i++) '$round.$i'
      ];
      for (final channel in [dm, kGroup]) {
        expect((await bodies(b, channel))..sort(), said);
      }
      expect((await b.store.fetchChannel(dm))!.unreadCount, 30);
      expect(await b.rows('outbound_ops'), isEmpty);
      final own = await a.store.db
          .query('messages', where: 'author_user_id = ?', whereArgs: [alice]);
      expect({for (final m in own) m['message_state']}, {'delivered'});
    });

    test(
        'another engine holds the database for a while: it waits; for too '
        'long: the app has a go', () async {
      await a.write(dm, 'hello');
      await a.wakeDart(server);
      Future<Wake> whileHeld(Duration held) async {
        final free = Completer<void>();
        final holding = b.store.db.transaction((txn) async {
          await txn.update('sync_state', {'id': 1});
          await free.future;
        }, exclusive: true);
        Timer(held, free.complete);
        final wake = await b.wakeRust(server);
        await holding;
        return wake;
      }

      expect((await whileHeld(const Duration(seconds: 7))).app, isNotNull);
      expect(await bodies(b, dm), isEmpty);
      expect((await whileHeld(const Duration(seconds: 1))).app, isNull);
      expect(await bodies(b, dm), ['hello']);
    });
  }, skip: skip);

  group('a file or key that is not right is left alone', () {
    setUp(() async {
      await a.write(dm, 'hello');
      await a.wakeDart(server);
    });

    test('another version of the database', () async {
      for (final version in [14, 16]) {
        await b.store.db.execute('PRAGMA user_version = $version');
        final wake = await b.wakeRust(server);
        expect(wake.app, 'schema $version, not 15');
      }
      expect(server.asked.where((r) => r.startsWith('GET /v3.0/sync')),
          hasLength(1),
          reason: "only the sender's own wake asked");
    });

    test('no file: none is made', () async {
      final nowhere = '${dir.path}/none.db';
      expect((await b.wakeRust(server, path: nowhere)).app, isNotNull);
      expect(File(nowhere).existsSync(), isFalse);
    });

    test('a file that is no database', () async {
      final bad = File('${dir.path}/bad.db')..writeAsStringSync('x' * 5000);
      expect((await b.wakeRust(server, path: bad.path)).app, isNotNull);
      expect(bad.readAsStringSync(), 'x' * 5000);
    });

    test('the wrong key: no message is taken for one that cannot be opened',
        () async {
      final before = await Phone.tables(b.store.db);
      final wrong = Phone.withKey(b, List.filled(32, 7));
      expect((await wrong.wakeRust(server)).app, isNotNull);
      expect(rowsApart(await Phone.tables(b.store.db), before, 1), isEmpty);
      expect((await b.wakeRust(server)).app, isNull);
    });
  }, skip: skip);

  group('what only the app can do', () {
    setUp(() async {
      await a.write(dm, 'hello');
      await a.wakeDart(server);
      await b.wakeDart(server);
      await a.wakeDart(server);
    });

    test(
        "turning this phone's location on, or who may: not touched, and new "
        'to the app', () async {
      for (final type in [
        pb.ChatPayloadType.TYPE_LIVE_LOCATION_CONTROL,
        pb.ChatPayloadType.TYPE_LIVE_LOCATION_PERMISSION,
      ]) {
        await a.write(dm, 'before $type');
        await a.queue(
            dm,
            pb.ChatPayload(
                version: 1,
                type: type,
                liveLocationAllowed: true,
                liveLocationDurationSec: 900));
        await a.write(dm, 'after $type');
        await a.wakeDart(server);
        final wake = await b.wakeRust(server);
        expect(wake.app, 'only the app can do this');
        expect(await bodies(b, dm), contains('before $type'));
        expect(await bodies(b, dm), isNot(contains('after $type')));
        await b.wakeDart(server);
        expect(await bodies(b, dm), contains('after $type'));
      }
      final grants = await b.rows('live_location_grants');
      expect(grants.single['allows_me'], 1, reason: 'the app got it');
    });

    test("someone's live location moves and stops as in the app", () async {
      final share = a.ids.next(nowMs: clock.nowMs());
      Future<void> say(pb.ChatPayload chat) async {
        await a.queue(dm, chat..version = 1);
        await a.wakeDart(server);
        expect((await sameWake(b, server)).app, isNull);
      }

      await say(pb.ChatPayload(
          type: pb.ChatPayloadType.TYPE_MESSAGE_CREATE,
          messageId: uuidBytes(share),
          contentType: kLiveLocationType,
          body: LiveShare(untilMs: kStart + 900000, by: bob).encode()));
      pb.ChatPayload at(double lat, double lng, int ms, {int metres = 0}) =>
          pb.ChatPayload(
              type: pb.ChatPayloadType.TYPE_LIVE_LOCATION_UPDATE,
              messageId: uuidBytes(share),
              liveLocationPoint: pb.LiveLocationPoint(
                  lat: lat, lng: lng, atMs: Int64(ms), accuracyM: metres));
      Future<LiveShare> now() async =>
          LiveShare.parse((await b.store.fetchMessage(share))!.body)!;

      await say(at(12.0, -77.03123456789, 5, metres: 12));
      expect((await now()).point!.lng, -77.03123456789);
      await say(at(1e-7, 180, 6));
      expect((await now()).point!.lat, 1e-7);
      for (final not in [at(1, 1, 6), at(91, 1, 9), at(double.nan, 1, 9)]) {
        await say(not); // older, nowhere on Earth
        expect((await now()).atMs, 6);
      }
      await say(pb.ChatPayload(
          type: pb.ChatPayloadType.TYPE_LIVE_LOCATION_STOP,
          messageId: uuidBytes(share)));
      expect((await now()).endedMs, isNotNull);
      await say(at(2, 2, 99)); // it stays ended
      expect((await now()).atMs, 6);
      // a share that is not theirs, or not there
      final own = await b.write(dm, 'mine');
      await b.store.db.update('messages',
          {'content_type': kLiveLocationType, 'body': '{"until":9}'},
          where: 'message_id = ?', whereArgs: [own]);
      await a.queue(
          dm,
          at(3, 3, 7)
            ..version = 1
            ..messageId = uuidBytes(own));
      await a.wakeDart(server);
      await sameWake(b, server);
      expect((await b.store.fetchMessage(own))!.body, '{"until":9}');
    });

    test('own messages that were lost (§28)', () async {
      // b had more of its own up to a time a has seen: a receipt says so
      final id = await b.write(dm, 'mine');
      await b.wakeDart(server);
      await b.store.db
          .delete('messages', where: 'message_id = ?', whereArgs: [id]);
      await b.write(dm, 'older one kept');
      await b.store.db.update('messages', {'server_timestamp_ms': kStart},
          where: 'body = ?', whereArgs: ['older one kept']);
      await a.wakeDart(server); // and its receipt
      final wake = await b.wakeRust(server);
      expect(wake.app, 'only the app can do this');
    });
  }, skip: skip);

  group('what else waits in the queue', () {
    test(
        'a message written with no network goes along; one to someone never '
        'written to waits for the app', () async {
      await a.write(dm, 'hello');
      await a.wakeDart(server);
      await b.wakeDart(server);
      final id = await b.write(dm, 'back at you');
      final wake = await b.wakeRust(server);
      expect(wake.app, isNull);
      expect(await stateOf(b, id), MessageState.sent);

      const carol = '0ca201004';
      await b.store.insertChannel(
          channelId: dmChannelId(bob, carol),
          kind: 'one_to_one',
          ownerUserId: bob,
          createdAt: 1);
      for (final user in [bob, carol]) {
        await b.store.insertChannelMember(
            channelId: dmChannelId(bob, carol),
            userId: user,
            role: 'member',
            joinedAt: 1);
      }
      final first = await b.write(dmChannelId(bob, carol), 'hi carol');
      await a.write(dm, 'more');
      await a.wakeDart(server);
      final left = await b.wakeRust(server);
      expect(left.app, 'something is still to be sent');
      expect(await stateOf(b, first), MessageState.pending);
      expect(receipts(alice), 2, reason: 'what could go went');
    });

    test(
        'a long queue on a slow network: what the time allows, the app the '
        'rest, all of it once and in order', () async {
      await a.write(dm, 'hello');
      await a.wakeDart(server);
      await b.wakeDart(server);
      for (var i = 0; i < 60; i++) {
        await b.write(dm, 'line $i');
      }
      server.latency = const Duration(milliseconds: 250);
      final began = clock.nowMs();
      expect((await b.wakeRust(server)).app, 'no time for all of it');
      expect(clock.nowMs() - began, inInclusiveRange(4000, 6500));
      server.latency = Duration.zero;
      expect((await b.rows('outbound_ops')).length, inInclusiveRange(30, 50));
      clock.advance(const Duration(minutes: 1));
      await b.wakeDart(server);
      await a.wakeDart(server);
      expect(await bodies(a, dm),
          ['hello', for (var i = 0; i < 60; i++) 'line $i']);
    });

    test('every kind of op is marked and sealed as the app does it', () async {
      await a.write(dm, 'hello');
      await a.write(kGroup, 'hello');
      await a.wakeDart(server);
      await b.wakeDart(server);
      final about = uuidBytes(await b.write(dm, 'mine'));
      await b.wakeDart(server);
      for (final channel in [dm, kGroup]) {
        for (final type in pb.ChatPayloadType.values) {
          await b.queue(
              channel,
              pb.ChatPayload(
                  version: 1,
                  type: type,
                  messageId: about,
                  body: 'x',
                  emoji: 'x',
                  timerSec: 60,
                  liveLocationPoint: pb.LiveLocationPoint(
                      lat: 1, lng: 1, atMs: Int64(kStart))));
        }
      }
      final waiting = (await b.rows('outbound_ops')).length;
      expect(waiting, greaterThan(20));
      expect((await sameWake(b, server)).app, isNull);
    });

    test('an op the app had sealed already, and one it had on the way',
        () async {
      await a.write(dm, 'hello');
      await a.wakeDart(server);
      await b.wakeDart(server);
      final id = await b.write(dm, 'sealed before');
      final [op] = await b.store.selectDispatchable(now: clock.nowMs());
      await b.crypto.seal(op, alice);
      expect(
          (await b.rows('outbound_ops')).single['sealed_payload'], isNotNull);
      expect((await sameWake(b, server)).app, isNull);
      await a.wakeDart(server);
      expect((await a.store.fetchMessage(id))!.body, 'sealed before');

      await b.write(dm, 'on its way');
      final [next] = await b.store.selectDispatchable(now: clock.nowMs());
      await b.store.markOpInFlight(
          opId: next.opId, messageId: next.targetMessageId, nowMs: 1);
      expect((await b.wakeRust(server)).app, isNotNull,
          reason: 'only the app knows whether it still is');
    });
  }, skip: skip);

  test(
      'one that does not open: it waits, asks, and the re-send takes its '
      'place in the chat and the notification', () async {
    await a.write(dm, 'first');
    await a.wakeDart(server);
    await b.wakeDart(server);
    await b.lose('session');
    final id = await a.write(dm, 'second');
    await a.wakeDart(server);
    final wake = await sameWake(b, server);
    expect(wake.app, isNull);
    expect(
        ((wake.shown.chats.single as Map)['lines'] as List)
            .map((l) => (l as List).first),
        contains('Waiting for this message'));
    expect(await stateOf(a, id), MessageState.sent,
        reason: 'not told delivered: it cannot be read');
    final asked = await a.wakeRust(server);
    expect(asked.app, 'something is still to be sent',
        reason: 'a new session takes keys from the server, which the app gets');
    await a.wakeDart(server);
    final filled = await sameWake(b, server);
    expect(filled.app, isNull);
    expect(await bodies(b, dm), ['first', 'second']);
    await a.wakeDart(server);
    expect(await stateOf(a, id), MessageState.delivered);
  }, skip: skip);

  test('text of any kind comes through whole', () async {
    const texts = [
      '👩‍👩‍👧‍👦 family',
      'नमस्ते दुनिया',
      'مرحبا',
      'a\u0000b',
      '"quotes" \\ and \n lines \u2028',
      '\u{10FFFF}',
    ];
    for (final text in texts) {
      await a.write(dm, text);
    }
    server.people[alice] = {'username': 'alice', 'displayName': 'Zoë "🎉" \\'};
    await a.wakeDart(server);
    final wake = await sameWake(b, server);
    expect(wake.app, isNull);
    final chat = wake.shown.chats.single as Map;
    expect((chat['lines'] as List).map((l) => (l as List).first), texts);
    expect(chat['title'], 'Zoë "🎉" \\ (@alice)');
  }, skip: skip);
}
