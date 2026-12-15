import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:vartalap/utils/coalesced.dart';

void main() {
  test('calls during a run share one more, after it', () async {
    final runs = <Completer<int>>[];
    final work = Coalesced<int>(() => (runs..add(Completer())).last.future);
    final first = work();
    final rest = [for (var i = 0; i < 6; i++) work()];
    expect(runs, hasLength(1), reason: 'one at a time');
    runs[0].complete(1);
    expect(await first, 1);
    await pumpEventQueue();
    expect(runs, hasLength(2));
    runs[1].complete(2);
    expect(await Future.wait(rest), everyElement(2));

    unawaited(work());
    expect(runs, hasLength(3), reason: 'nothing running: at once');
    runs[2].complete(3);
  });

  test('a failed run and a stuck one hold nobody up', () async {
    var runs = 0;
    final work = Coalesced<int>(() async {
      if (++runs == 1) throw StateError('failed');
      return runs == 3 ? await Completer<int>().future : runs;
    }, stuckAfter: const Duration(milliseconds: 50));
    final failed = work();
    final next = work();
    await expectLater(failed, throwsStateError);
    expect(await next, 2);

    unawaited(work()); // the third never ends
    expect(await work().timeout(const Duration(seconds: 2)), 4);
  });
}
