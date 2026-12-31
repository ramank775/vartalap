/// Holds the Rust receiver (rust/store) against the Dart one: every op a test
/// pushes is also given to Rust, on a copy of the database from just before,
/// and must leave the same rows in every table. Needs
/// `cargo build --manifest-path rust/Cargo.toml --examples`.
library;

import 'dart:convert';
import 'dart:io';

import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:test/test.dart';
import 'package:vartalap_sync/vartalap_sync.dart';
import 'package:vartalap_transport/vartalap_transport.dart'
    show InboundEnvelope;

final _binary = Platform.environment['RUST_RECEIVE'] ??
    '../../rust/target/debug/examples/receive';

/// Every row of every table, in an order of its own.
Future<Map<String, List<String>>> _rows(Database db) async => {
      for (final table in await db.query('sqlite_master',
          where: "type = 'table' AND name NOT LIKE 'sqlite_%'"))
        table['name'] as String: [
          for (final row in await db.query(table['name'] as String))
            jsonEncode(row),
        ]..sort()
    };

/// Call at the top of `main`.
void checkRust() {
  // CI builds it; a silent skip there would hide a break
  if (!File(_binary).existsSync() && Platform.environment['CI'] != 'true') {
    print('Not checked against Rust: $_binary is not built');
    return;
  }
  // run after each test: some count how often the server is asked
  final checks = <Future<void> Function()>[];
  late Directory dir;
  setUpAll(() async {
    dir = await Directory.systemTemp.createTemp('rust_check');
    var n = 0;
    InboundReceiver.check = (r, env, apply) async {
      // sealed payloads: test/services/rust_receive_test.dart
      if (r.open != null) return apply();
      final path = '${dir.path}/${n++}.db';
      await r.store.db.execute('VACUUM INTO ?', [path]);
      final job = {
        'db': path,
        'user': r.localUserId,
        'read_receipts': r.dmReadReceipts?.call() ?? true,
        'asked': [
          for (final MapEntry(:key, :value) in r.asked.entries)
            [...key.split('|'), value.since, value.upTo]
        ],
        'now': r.clock.nowMs(),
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
        },
      };
      Object? refused;
      try {
        await apply();
      } catch (e) {
        refused = e;
        rethrow;
      } finally {
        // the app fetches a profile meanwhile, which is no part of the op
        final skipped = r.resolveProfile == null ? '' : 'contacts';
        final want = await _rows(r.store.db)..remove(skipped);
        checks.add(() async {
          var answer = await _receive(job);
          // refused: the server could not be asked for the group
          if (answer['unknown_group'] case final String id
              when refused == null) {
            final roster = await r.resolveGroup?.call(id);
            answer = await _receive({
              ...job,
              'group': roster == null
                  ? false
                  : {
                      'name': roster.name,
                      'avatar_url': roster.avatarUrl,
                      'roles': roster.roles,
                      'created_at': roster.createdAt,
                    },
            });
          }
          final db = await databaseFactoryFfi.openDatabase(path,
              options: OpenDatabaseOptions(singleInstance: false));
          final got = await _rows(db)..remove(skipped);
          await db.close();
          expect(answer['effects'] == null, refused != null,
              reason: 'Rust said $answer, Dart $refused, of $env');
          expect(got, want, reason: 'Rust, after op ${env.opId}');
        });
      }
    };
  });
  tearDown(() async {
    final all = checks.toList();
    checks.clear();
    await Future.wait([for (final check in all) check()]);
  });
  tearDownAll(() async {
    InboundReceiver.check = null;
    await dir.delete(recursive: true);
  });
}

Future<Map<String, Object?>> _receive(Map<String, Object?> job) async {
  final rust = await Process.start(_binary, []);
  rust.stdin.write(jsonEncode(job));
  await rust.stdin.close();
  final said = await Future.wait([
    rust.stdout.transform(utf8.decoder).join(),
    rust.stderr.transform(utf8.decoder).join(),
  ]);
  if (await rust.exitCode != 0) throw StateError('Rust: ${said[1]}');
  return jsonDecode(said[0]) as Map<String, Object?>;
}
