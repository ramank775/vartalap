import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:vartalap_store/vartalap_store.dart';
import 'package:vartalap_transport/vartalap_transport.dart';

import 'clock.dart';

/// The Rust core with the account open (packages/vartalap_core, `Core.ask`).
typedef AskCore = Future<Map<String, dynamic>> Function(
    Map<String, Object?> what);

/// Asks our server's API: a GET of the path, or a POST of the JSON body. The
/// answer's status and bytes; throws if none came.
typedef AskServer = Future<(int, List<int>)> Function(String path, String? body);

/// Sends what is queued for the socket by way of the Rust core, which picks,
/// seals, repeats and gives up (rust/core/src/turn.rs). This is its wire: it
/// takes the core's frames and questions to the server, and brings back what
/// that says.
class CoreSender {
  final AskCore core;
  final AskServer server;
  final ChatStore store;
  final Transport wire;
  final Clock clock;

  /// Whether the server takes us for signed in.
  final bool Function() signedIn;

  /// It does not.
  final void Function() onAuthFailure;

  /// The core failed several times in a row.
  final void Function() onBroken;

  CoreSender({
    required this.core,
    required this.server,
    required this.store,
    required this.wire,
    required this.clock,
    required this.signedIn,
    required this.onAuthFailure,
    required this.onBroken,
  });

  /// What the server said since the last turn, as `running.rs` takes it.
  final _acks = <List<Object?>>[];
  final _answers = <Map<String, Object?>>[];

  Timer? _due;
  Future<void>? _running;
  bool _again = false, _stopped = false;
  int _failed = 0;

  void onAck(AckFrame ack) {
    _acks.add([ack.opId, ..._said(ack.outcome)]);
    unawaited(run());
  }

  static List<Object?> _said(AckOutcome outcome) => switch (outcome) {
        AckSuccess(:final serverTimestampMs) => ['ok', serverTimestampMs],
        AckTransientReject(:final serverRetryAfter, :final reason) => [
            'later',
            serverRetryAfter?.inMilliseconds,
            reason ?? 'transient'
          ],
        AckPermanentReject(:final reason) => ['never', reason],
        AckAuthFailure() => ['auth'],
      };

  /// Something may be due: turn after turn, until nothing is.
  Future<void> run() {
    _again = true;
    return _running ??= _run();
  }

  Future<void> _run() async {
    try {
      while (_again && !_stopped) {
        _again = false;
        // the acks of one frame come one by one
        if (_acks.isNotEmpty) await Future<void>(() {});
        await _turn();
      }
    } finally {
      _running = null;
    }
  }

  Future<void> _turn() async {
    final acks = [..._acks], answers = [..._answers];
    _acks.clear();
    _answers.clear();
    final Map<String, dynamic> turn;
    try {
      turn = await core({
        'turn': {
          'now': clock.nowMs(),
          'online': signedIn() && wire.currentState == TransportState.connected,
          'acks': acks,
          'answers': answers,
        }
      });
    } catch (e) {
      if (_stopped) return;
      print('SyncScheduler: the core: $e');
      // to say again at the next tick; what it took in already does no harm
      _acks.insertAll(0, acks);
      _answers.insertAll(0, answers);
      if (++_failed >= 3) {
        _stopped = true;
        onBroken();
      }
      return;
    }
    _failed = 0;
    for (final line in turn['log'] as List) {
      print(line);
    }
    if (_stopped) return;
    if (turn['changed'] as bool) {
      store.notifyChanged(const {'outbound_ops', 'messages', 'channels'});
    }
    if (turn['signedOut'] as bool) onAuthFailure();
    for (final asked in turn['questions'] as List) {
      unawaited(_ask(asked as Map<String, dynamic>));
    }
    if (turn['frame'] case final String frame) {
      _again = true;
      final ops = (turn['ops'] as List).cast<String>();
      try {
        await wire.send(OutboundFrame.whole(base64Decode(frame), ops));
      } catch (e) {
        // the socket went meanwhile: as if it had gone a moment later
        for (final op in ops) {
          _acks.add([op, 'later', 1000, 'send_threw:${e.runtimeType}']);
        }
      }
    }
    _due?.cancel();
    if (turn['next'] case final int at) {
      _due = Timer(Duration(milliseconds: max(1, at - clock.nowMs())),
          () => unawaited(run()));
    }
  }

  Future<void> _ask(Map<String, dynamic> asked) async {
    try {
      final (status, body) =
          await server(asked['path'] as String, asked['body'] as String?)
              .timeout(const Duration(seconds: 15));
      _answers.add({...asked, 'status': status, 'answer': base64Encode(body)});
    } catch (e) {
      print('SyncScheduler: no answer to ${asked['path']}: $e');
      _answers.add(asked);
    }
    await run();
  }

  /// Nothing goes out any more; what the core is at is over when this is.
  Future<void> stop() async {
    _stopped = true;
    _due?.cancel();
    await _running;
  }
}
