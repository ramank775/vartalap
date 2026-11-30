/// Tester mode's log (decision 281): written only while on, scrubbed,
/// two files at most, deleted when turned off.
library vartalap.services.tester_log_test;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vartalap/services/tester_log.dart';

void main() {
  late Directory dir;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    dir = Directory.systemTemp.createTempSync('tester_log');
  });

  tearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  test('off, nothing is written', () {
    TesterLog(dir).add('ws', 'connected');
    expect(dir.listSync(), isEmpty);
  });

  test('on, lines are stamped, tagged and scrubbed', () async {
    final log = TesterLog(dir, engine: 'wake');
    await log.setEnabled(true);
    expect((await SharedPreferences.getInstance()).getBool(TesterLog.prefKey),
        isTrue);
    log.add(
      'ws',
      'connect failed for +919812345678 and 9812345678 with accesskey.ab-12 '
          'rt_0123456789abcdef Bearer eyJhbGc',
    );
    final text = File('${dir.path}/log-0.txt').readAsStringSync();
    expect(text, contains('[wake/tester] Tester mode on'));
    expect(
      text,
      contains('[wake/ws] connect failed for +… and … with accesskey.… '
          'rt_… Bearer …'),
    );
    expect(text, isNot(contains('9812345678')));
    expect(text, matches(RegExp(r'^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d')));
  });

  test('rolls over into two files at most; export is oldest first', () async {
    final log = TesterLog(dir, maxBytes: 200);
    await log.setEnabled(true);
    for (var i = 0; i < 50; i++) {
      log.add('t', 'line $i ${'x' * 20}');
    }
    expect(dir.listSync().map((f) => f.uri.pathSegments.last).toSet(),
        {'log-0.txt', 'log-1.txt'});
    expect(File('${dir.path}/log-0.txt').lengthSync(), lessThan(400));

    final numbers = RegExp(r'line (\d+)')
        .allMatches(log.export()!.readAsStringSync())
        .map((m) => int.parse(m[1]!))
        .toList();
    expect(numbers.last, 49);
    expect(numbers, [...numbers]..sort());
  });

  test('off deletes the log, and there is nothing to send', () async {
    final log = TesterLog(Directory('${dir.path}/tester-logs'));
    expect(log.export(), isNull);
    await log.setEnabled(true);
    log.add('t', 'something');
    expect(log.export(), isNotNull);

    await log.setEnabled(false);
    expect(Directory('${dir.path}/tester-logs').existsSync(), isFalse);
    expect(log.export(), isNull);
    log.add('t', 'after');
    expect(Directory('${dir.path}/tester-logs').existsSync(), isFalse);
  });
}
