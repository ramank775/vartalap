/// The app's background jobs, the check for messages and the sending of what is
/// left, by the Rust core (packages/vartalap_core/rust/vartalap/src/job.rs) and
/// by the app's own parts: both must do the same. Needs `cargo build --examples`
/// in packages/vartalap_core/rust.
library vartalap.services.rust_job_test;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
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
    dir = await Directory.systemTemp.createTemp('rust_job');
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
      };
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

  Future<List<String?>> texts(Phone phone, String channel) async => [
        for (final m
            in (await phone.store.fetchChannelMessages(channel)).reversed)
          m.body
      ];

  /// They have talked: each has the other's keys.
  Future<void> met() async {
    await a.write(dm, 'hi');
    await a.wakeDart(server);
    await b.wakeDart(server);
    await a.wakeDart(server);
  }

  test('the check finds what a push did not bring', () async {
    await a.write(dm, 'one');
    await a.write(kGroup, 'two');
    await a.wakeDart(server);
    final wake = await sameWake(b, server, job: 'check');
    expect((wake.app, wake.later), (null, null));
    expect(wake.shown.chats, hasLength(2));
  }, skip: skip);

  test('the check says nothing when there is nothing', () async {
    final wake = await sameWake(b, server, job: 'check');
    expect((wake.app, wake.later), (null, null));
    expect(wake.shown.unexplained, isFalse,
        reason: 'only a push that brings nothing is "New activity"');
  }, skip: skip);

  test('what is left goes, and is not fetched or shown', () async {
    await met();
    await b.write(dm, 'first');
    await b.write(kGroup, 'second');
    await b.write(dm, 'third');
    await a.write(dm, 'unseen');
    await a.wakeDart(server);
    final asked = server.asked.length;
    final wake = await sameWake(b, server, job: 'send');
    expect((wake.app, wake.later), (null, null));
    expect(wake.shown.chats, isEmpty);
    expect(server.asked.skip(asked).where((r) => r.startsWith('GET')), isEmpty);
    await a.wakeRust(server);
    expect(await texts(a, dm), containsAllInOrder(['first', 'third']));
    expect(await texts(a, kGroup), ['second']);
  }, skip: skip);

  test('nothing left: done at once, nobody asked', () async {
    final asked = server.asked.length;
    final wake = await b.wakeRust(server, job: 'send');
    expect((wake.app, wake.later), (null, null));
    expect(server.asked.length, asked);
  }, skip: skip);

  test('no answer: later, and then once', () async {
    await met();
    await b.write(dm, 'hello');
    server.faults.addAll([for (var i = 0; i < 40; i++) Fault.cut]);
    final wake = await b.wakeRust(server, job: 'send');
    expect(wake.app, isNull);
    expect(wake.later, isNotNull);
    server.faults.clear();
    clock.advance(const Duration(minutes: 10));
    expect((await b.wakeRust(server, job: 'send')).later, isNull);
    await a.wakeRust(server);
    expect(await texts(a, dm), ['hi', 'hello']);
  }, skip: skip);

  test('what only the app can send is for the app, not for later', () async {
    Future<void> forTheApp(String why) async {
      final wake = await b.wakeRust(server, job: 'send');
      expect(wake.app, isNotNull, reason: why);
      expect(wake.later, isNull, reason: why);
      clock.advance(const Duration(minutes: 10));
    }

    await met();
    for (final fault in [Fault.signedOut, Fault.tooOld, Fault.refused]) {
      await b.write(dm, 'hello');
      server.faults.add(fault);
      await forTheApp('$fault');
    }
    await b.wakeDart(server);
    await b.write(dm, 'who are you again?');
    await b.lose('session');
    await forTheApp('keys to ask for');
  }, skip: skip);
}
