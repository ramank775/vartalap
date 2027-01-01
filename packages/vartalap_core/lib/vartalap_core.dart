/// The running app's way into the core in Rust (rust/vartalap/src/dart.rs).
library vartalap_core;

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

const _so = 'libvartalap_core.so';

/// An account open in the core. It waits for the database on a thread of its
/// own, never on the one that draws.
class Core {
  final Isolate _worker;
  final String _library;
  final SendPort _asks;
  final ReceivePort _answers;
  final _waiting = Queue<Completer<Map<String, dynamic>>>();
  late final Object _phone;
  bool _closed = false;

  Core._(this._worker, this._library, this._asks, this._answers);

  /// Opens [user]'s database at [db], which must be there; [key] is its
  /// records' wrapping key. Throws if it cannot.
  static Future<Core> open({
    required String db,
    required String user,
    required String device,
    required Uint8List key,
    String library = _so,
  }) async {
    final answers = ReceivePort();
    final asks = Completer<SendPort>();
    Core? core;
    answers.listen((Object? said) {
      if (said is SendPort) {
        asks.complete(said);
      } else if (said is Map<String, dynamic>) {
        core!._waiting.removeFirst().complete(said);
      } else {
        // an error, or the thread's end: nothing more comes
        final why = StateError('the core stopped: $said');
        if (!asks.isCompleted) asks.completeError(why);
        core?._end(why);
        answers.close();
      }
    });
    final worker = await Isolate.spawn(_work, (answers.sendPort, library),
        onError: answers.sendPort,
        onExit: answers.sendPort,
        debugName: 'core');
    core = Core._(worker, library, await asks.future, answers);
    // Android ends a Flutter in the background without a word, and its threads
    // go on
    Isolate.current.addOnExitListener(core._asks, response: _gone);
    try {
      final opened = await core._ask({
        'open': {
          'db': db,
          'user': user,
          'device': device,
          'key': base64Encode(key),
        }
      });
      core._phone = opened['phone'] as Object;
    } catch (_) {
      core._stop();
      rethrow;
    }
    return core;
  }

  /// One thing for the core to do (`running::ask`), after those asked before.
  Future<Map<String, dynamic>> ask(Map<String, Object?> what) =>
      _ask({...what, 'phone': _phone});

  Future<Map<String, dynamic>> _ask(Map<String, Object?> what) async {
    if (_closed) throw StateError('the core is closed');
    final answer = Completer<Map<String, dynamic>>();
    _waiting.add(answer);
    _asks.send(what);
    final said = await answer.future;
    if (said['error'] case final String why) throw StateError(why);
    return said;
  }

  /// What needs no account (`dart.rs`), at once: it takes as long as it takes.
  /// Throws where there is no core.
  static Map<String, dynamic> now(Map<String, Object?> what,
      {String library = _so}) {
    final said = _call(DynamicLibrary.open(library), what);
    if (said['error'] case final String why) throw StateError(why);
    return said;
  }

  /// What the server holds for us, asked with the first packet where it can be
  /// (`online::fetch`). On a thread of its own: it waits for the network.
  Future<Map<String, dynamic>> fetch(Map<String, Object?> of) async {
    if (_closed) throw StateError('the core is closed');
    final (library, phone) = (_library, _phone);
    final said = await Isolate.run(
        () => _call(DynamicLibrary.open(library), {'fetch': of, 'phone': phone}),
        debugName: 'fetch');
    if (said['error'] case final String why) throw StateError(why);
    return said;
  }

  /// After what was asked before.
  Future<void> close() async {
    if (_closed) return;
    await ask({'close': true});
    _stop();
  }

  static const _gone = 'gone';

  void _stop() {
    Isolate.current.removeOnExitListener(_asks);
    _end(StateError('the core is closed'));
    _answers.close();
    _worker.kill();
  }

  void _end(Object why) {
    _closed = true;
    while (_waiting.isNotEmpty) {
      _waiting.removeFirst().completeError(why);
    }
  }

  static void _work((SendPort, String) start) {
    final (answers, library) = start;
    final core = DynamicLibrary.open(library);
    Object? phone;
    final asks = ReceivePort();
    asks.listen((Object? what) {
      if (what == _gone) {
        asks.close();
        if (phone == null) return;
        what = {'phone': phone, 'close': true};
      }
      final said = _call(core, what);
      phone ??= said['phone'];
      answers.send(said);
    });
    answers.send(asks.sendPort);
  }

  static Map<String, dynamic> _call(DynamicLibrary core, Object? what) {
    final ask = core.lookupFunction<Pointer<Utf8> Function(Pointer<Uint8>, Size),
        Pointer<Utf8> Function(Pointer<Uint8>, int)>('vartalap_core_ask');
    final free = core.lookupFunction<Void Function(Pointer<Utf8>),
        void Function(Pointer<Utf8>)>('vartalap_core_free');
    final json = utf8.encode(jsonEncode(what));
    final given = malloc<Uint8>(json.length);
    given.asTypedList(json.length).setAll(0, json);
    final text = ask(given, json.length);
    malloc.free(given);
    final answer = text.toDartString();
    free(text);
    return jsonDecode(answer) as Map<String, dynamic>;
  }
}

