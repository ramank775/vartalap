/// The Rust core for a test of the app: what the app calls in its own process,
/// in one beside it (packages/vartalap_core/rust/vartalap/examples/app.rs says
/// why).
library vartalap.core_process;

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:vartalap_store/vartalap_store.dart';

final _app = Platform.environment['RUST_APP'] ??
    'packages/vartalap_core/rust/target/debug/examples/app';

/// Why a test that needs it is skipped; null if it is there, and in CI, where it
/// has to be.
final String? skipCore =
    File(_app).existsSync() || Platform.environment['CI'] == 'true'
        ? null
        : 'cargo build --examples in packages/vartalap_core/rust';

/// [store], waiting about 5 s for the core's lock, as the app does. `flutter test`
/// runs with Dart's profiler: its signals end each of SQLite's short sleeps
/// early, and of the app's 5 s only some 80 ms are left.
Future<ChatStore> patient(ChatStore store) async {
  await store.db.execute('PRAGMA busy_timeout = 300000');
  return store;
}

class CoreProcess {
  final Process _process;
  final _waiting = Queue<Completer<Map<String, dynamic>>>();
  late final Object _phone;

  CoreProcess._(this._process) {
    _process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) => _waiting
            .removeFirst()
            .complete(jsonDecode(line) as Map<String, dynamic>));
    _process.stderr.listen(stderr.add);
  }

  static Future<CoreProcess> open({
    required String db,
    required String user,
    required String device,
    required List<int> key,
  }) async {
    final core = CoreProcess._(await Process.start(_app, []));
    final opened = await core._ask({
      'open': {
        'db': db,
        'user': user,
        'device': device,
        'key': base64Encode(key),
      }
    });
    core._phone = opened['phone'] as Object;
    return core;
  }

  Future<Map<String, dynamic>> ask(Map<String, Object?> what) =>
      _ask({...what, 'phone': _phone});

  /// [Core.fetch].
  Future<Map<String, dynamic>> fetch(Map<String, Object?> of) =>
      ask({'fetch': of});

  /// What needs no open account ([Core.now]), or a `job` that Kotlin has the same
  /// process do (`NativeWake.fetch`).
  Future<Map<String, dynamic>> now(Map<String, Object?> what) => _ask(what);

  Future<Map<String, dynamic>> _ask(Map<String, Object?> what) async {
    final answer = Completer<Map<String, dynamic>>();
    _waiting.add(answer);
    _process.stdin.writeln(jsonEncode(what));
    final said = await answer.future;
    if (said['error'] case final String why) throw StateError(why);
    return said;
  }

  Future<void> close() async {
    await ask({'close': true});
    await _process.stdin.close();
    await _process.exitCode;
  }
}
