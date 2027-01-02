/// Holds the Rust receiver (vartalap_core) against the Dart one: every op a test
/// pushes is also given to Rust, on a copy of the database from just before,
/// and must leave the same rows in every table. Needs
/// `cargo build --manifest-path packages/vartalap_core/rust/Cargo.toml --examples`.
library;

import 'dart:convert';
import 'dart:io';

import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:test/test.dart';
import 'package:vartalap_sync/vartalap_sync.dart';

final _binary = Platform.environment['RUST_RECEIVE'] ??
    '../vartalap_core/rust/target/debug/examples/receive';

/// Every row of every table, in an order of its own.
Future<Map<String, List<String>>> _rows(Database db) async => {
      for (final table in await db.query('sqlite_master',
          where: "type = 'table' AND name NOT LIKE 'sqlite_%'"))
        table['name'] as String: [
          for (final row in await db.query(table['name'] as String))
            jsonEncode(row),
        ]..sort()
    };

/// What the receiver told the app of the op, in the words of the Rust
/// `Effect`s; null leaves them unchecked.
List<String>? told;

late Directory _dir;
int _copies = 0;

/// Run after each test: some count how often the server is asked.
final _checks = <Future<void> Function()>[];

final _built = File(_binary).existsSync();

/// Runs [apply] on [r]'s database and leaves [job] to do the same, by Rust, on
/// a copy from before.
Future<void> against(InboundReceiver r, Map<String, Object?> job,
    Future<void> Function() apply) async {
  if (!_built) return apply();
  final path = '${_dir.path}/${_copies++}.db';
  // as every account has it (E2eeRecordStore.createSchema); empty here
  await r.store.db.execute('CREATE TABLE IF NOT EXISTS e2ee_records '
      '(namespace TEXT, record_key TEXT, value BLOB, '
      'PRIMARY KEY (namespace, record_key))');
  await r.store.db.execute('VACUUM INTO ?', [path]);
  job = {
    ...job,
    'db': path,
    'user': r.localUserId,
    'read_receipts': r.dmReadReceipts?.call() ?? true,
    'asked': [
      for (final MapEntry(:key, :value) in r.asked.entries)
        [...key.split('|'), value.since, value.upTo]
    ],
    'now': r.clock.nowMs(),
  };
  told?.clear();
  final before = await _rows(r.store.db);
  Object? refused;
  try {
    await apply();
  } catch (e) {
    refused = e;
    rethrow;
  } finally {
    // the app fetches a profile meanwhile, which is no part of the op
    final skipped = r.resolveProfile == null ? '' : 'contacts';
    // one that fails is not stored at all; Dart may leave a part of it
    final want = refused == null ? await _rows(r.store.db) : before
      ..remove(skipped);
    await Future<void>(() {}); // the streams' turn
    final effects = told?.toList();
    _checks.add(() async {
      var answer = await _receive(job);
      // refused: the server could not be asked for the group
      if (answer['unknown_group'] case final String id when refused == null) {
        answer = await _receive(
            {...job, 'group': rosterJson(await r.resolveGroup?.call(id))});
      }
      final db = await databaseFactoryFfi.openDatabase(path,
          options: OpenDatabaseOptions(singleInstance: false));
      final got = await _rows(db)..remove(skipped);
      await db.close();
      expect(answer['effects'] == null, refused != null,
          reason: 'Rust said $answer, Dart $refused, of $job');
      expect(got, want, reason: 'Rust, after $job');
      if (effects == null || refused != null) return;
      final unnamed = (answer['effects'] as List)
        // names and the gallery: the app finds out by itself
        ..removeWhere((e) => (e as String).startsWith(RegExp('Unnamed|Media')));
      expect(unnamed, effects, reason: 'Rust tells the app, of $job');
    });
  }
}

/// False for a group the server does not show us.
Object rosterJson(GroupRoster? roster) => roster == null
    ? false
    : {
        'name': roster.name,
        'avatar_url': roster.avatarUrl,
        'roles': roster.roles,
        'created_at': roster.createdAt,
      };

/// Call at the top of `main`.
void checkRust() {
  if (!_built) {
    // CI builds it; a silent skip there would hide a break
    if (Platform.environment['CI'] == 'true') {
      test('the Rust receiver is built', () => fail('$_binary is missing'));
    }
    print('Not checked against Rust: $_binary is not built');
    return;
  }
  setUpAll(() async {
    _dir = await Directory.systemTemp.createTemp('rust_check');
    InboundReceiver.check = (r, env, apply) => r.open != null
        ? apply() // sealed payloads: test/services/rust_receive_test.dart
        : against(
            r,
            {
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
            },
            apply);
  });
  tearDown(() async {
    final all = _checks.toList();
    _checks.clear();
    // a few at a time: each is a process of its own
    await Future.wait([
      for (var lane = 0; lane < 4; lane++)
        () async {
          for (var i = lane; i < all.length; i += 4) {
            await all[i]();
          }
        }()
    ]);
  });
  tearDownAll(() async {
    InboundReceiver.check = null;
    await _dir.delete(recursive: true);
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
