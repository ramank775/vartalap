/// Two phones, one or both put back to an older state (a backup, an emulator):
/// what the other sent since does not open, and each op of it is asked for again.
/// Needs `cargo build --examples` in packages/vartalap_core/rust.
library vartalap.services.rust_resend_test;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:vartalap_store/vartalap_store.dart';
import 'package:vartalap_sync/vartalap_sync.dart';

import '../core_process.dart';
import 'rust_app_test.dart' show OpenApp;
import 'two_phones.dart';

const alice = '0a11ce001', bob = '0b0b00002';
final dm = dmChannelId(alice, bob);

void main() {
  sqfliteFfiInit();

  late Directory dir;
  late FakeClock clock;
  late Server server;
  late Phone a, b;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('rust_resend');
    clock = FakeClock(kStart);
    published.clear();
    a = await Phone.on(
        dir, alice, '0190aaaa-0000-4000-8000-00000000000a', clock);
    b = await Phone.on(dir, bob, '0190aaaa-0000-4000-8000-00000000000b', clock);
    server = Server(clock)..devices.addAll({alice: a.device, bob: b.device});
    await a.dm(bob);
    await b.dm(alice);
  });
  tearDown(() async {
    await a.close();
    await b.close();
    await dir.delete(recursive: true);
  });

  Future<List<Map<String, Object?>>> keysOf(Phone p) =>
      p.rows('e2ee_records');
  Future<void> putBack(Phone p, List<Map<String, Object?>> then) =>
      p.store.db.transaction((t) async {
        await t.delete('e2ee_records', where: "namespace != 'sent'");
        for (final row in then) {
          if (row['namespace'] != 'sent') await t.insert('e2ee_records', row);
        }
      });
  /// More than the 40 sessions a phone keeps.
  const many = 45;

  for (final (rustA, rustB) in [(true, true), (true, false), (false, false)]) {
    for (final channel in [dm, kGroup]) {
      test('$many ${channel == dm ? 'each way' : 'in a group'}, '
          '${rustA ? 'Rust' : 'Dart'} and ${rustB ? 'Rust' : 'Dart'}: all come '
          'back, each asked for and sent once', () async {
        if (channel == kGroup) {
          server.groups[kGroup] = {
            'name': 'Trip',
            'members': [alice, bob],
            'roles': {alice: 'owner'},
            'created_at': 1,
          };
          await a.group([alice, bob]);
          await b.group([alice, bob]);
        }
        final apps = [
          await OpenApp.start(a, server, rust: rustA),
          await OpenApp.start(b, server, rust: rustB),
        ];
        Future<void> send() async {
          for (final app in apps) {
            app.scheduler.tickSoon();
            await app.allSent();
          }
        }

        Future<void> talk(int times) async {
          for (var i = 0; i < times; i++) {
            for (final phone in [a, b]) {
              await phone.write(channel, '${phone.user} says $i');
              await send();
              for (final app in apps) {
                await app.pull();
              }
            }
          }
        }

        int ops() => server.timeline.values.fold(0, (all, t) => all + t.length);
        await talk(2);
        final then = [await keysOf(a), await keysOf(b)];
        await talk(3);
        for (var i = 0; i < many; i++) {
          clock.advance(const Duration(milliseconds: 1));
          await a.write(channel, 'from a $i');
          await b.write(channel, 'from b $i');
        }
        await send();
        clock.advance(const Duration(milliseconds: 1));
        await putBack(a, then[0]);
        await putBack(b, then[1]);

        final before = ops();
        for (var last = -1; last != ops();) {
          last = ops();
          for (final app in apps) {
            await app.pull();
            await send();
          }
        }
        for (final phone in [a, b]) {
          final rows = await phone.rows('messages');
          expect(rows.where((m) => m['content_type'] == kUndecryptedType),
              isEmpty, reason: 'still waited for at ${phone.user}');
          expect({for (final m in rows) m['body']},
              containsAll([for (var i = 0; i < many; i++) ...['from a $i', 'from b $i']]));
        }
        // and a few that hand over keys
        expect(ops() - before, lessThan(4 * many + 20));
        for (final app in apps) {
          await app.close();
        }
      }, skip: skipCore);
    }
  }
}
