import 'dart:async';

/// Runs [_work] one at a time. Calls made while it runs share a single
/// further run after it: what they are about may be newer than what the
/// running one asked for. One running for [stuckAfter] is not waited for.
class Coalesced<T> {
  Coalesced(this._work, {this.stuckAfter = const Duration(seconds: 2)});

  final Future<T> Function() _work;
  final Duration stuckAfter;

  Future<T>? _running;
  Future<T>? _next;
  final _age = Stopwatch();

  Future<T> call() {
    final running = _running;
    if (running == null || _age.elapsed >= stuckAfter) return _start();
    return _next ??= _after(running);
  }

  Future<T> _after(Future<T> running) async {
    try {
      await running.timeout(stuckAfter);
    } catch (_) {
      // stuck, or failed: its own callers have the error
    }
    _next = null;
    return call();
  }

  Future<T> _start() {
    _age
      ..reset()
      ..start();
    late final Future<T> run;
    run = _work().whenComplete(() {
      if (identical(_running, run)) _running = null;
    });
    return _running = run;
  }
}
