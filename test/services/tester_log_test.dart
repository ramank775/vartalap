/// Tester mode's log (decision 281): written only while on, scrubbed,
/// two files at most, deleted when turned off.
library vartalap.services.tester_log_test;

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vartalap/services/tester_log.dart';
import 'package:vartalap_transport/vartalap_transport.dart';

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

  test('an invite link loses its number', () {
    expect(
      TesterLog.scrub('wa.me/919812345678 whatsapp://send?phone=919812345678 '
          'sms:+919812345678 smsto:0221234567'),
      'wa.me/… whatsapp://send?phone=… sms:… smsto:…',
    );
  });

  test('links lose their query (a signature), files their names', () {
    expect(
      TesterLog.scrub('ClientException: abort, '
          'uri=https://r2.example/m/f1.mp4?X-Amz-Signature=abc&X-Amz-Date=1, '
          "path = '/data/user/0/app/assets/17/VID_20261213_1008.mp4', "
          '/storage/emulated/0/DCIM/notes, https://api.example/data/x'),
      'ClientException: abort, uri=https://r2.example/m/f1.mp4?…, '
      "path = '<file.mp4>', <file>, https://api.example/data/x",
    );
  });

  test('a caught failure says what was being done; only an unexpected one '
      'says where it came from', () {
    final lines = <String>[];
    final saved = debugPrint;
    debugPrint = (m, {wrapWidth}) => lines.add(m!);
    addTearDown(() => debugPrint = saved);
    final stack = StackTrace.current;

    logFailure('Timeline post',
        const AuthClientException('createPost', 403, 'NOT_CONNECTED', null),
        stack);
    logFailure('Timeline post', const SocketException('abort'), stack);
    logFailure('Timeline post', StateError('Nobody to share this with'), stack);

    expect(lines[0],
        'Timeline post failed: AuthClientException(createPost): NOT_CONNECTED — ');
    expect(lines[1], 'Timeline post failed: SocketException: abort');
    expect(lines[2],
        startsWith('Timeline post failed: Bad state: Nobody to share this with\n#0'));
  });

  test('"check your connection" only when it was the network', () {
    expect(couldNot('post', const SocketException('abort')),
        "Couldn't post. Check your connection and try again.");
    expect(
        couldNot('post',
            const AuthClientException('presignUpload', 400, null, null)),
        "Couldn't post. Try again.");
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

  test('old lines go by themselves, and so does the copy that was sent', () {
    final now = DateTime.now().toUtc();
    File file(String name) => File('${dir.path}/$name');
    void write(String name, {required int began, required int ended}) {
      DateTime ago(int days) => now.subtract(Duration(days: days));
      file(name)
        ..writeAsStringSync('${ago(began).toIso8601String()} [app/t] first\n'
            '${ago(ended).toIso8601String()} [app/t] last\n')
        ..setLastModifiedSync(ago(ended));
    }

    Set<String> left() =>
        dir.listSync().map((f) => f.uri.pathSegments.last).toSet();
    final log = TesterLog(dir)..enabled.value = true;

    write('log-1.txt', began: 9, ended: 6);
    write('log-0.txt', began: 6, ended: 0);
    write('vartalap-log.txt', began: 9, ended: 0);
    log.trim();
    expect(left(), {'log-1.txt', 'log-0.txt', 'vartalap-log.txt'},
        reason: 'nothing is old, and the email app may still read the copy');

    write('log-1.txt', began: 20, ended: 9);
    write('log-0.txt', began: 9, ended: 0);
    write('vartalap-log.txt', began: 20, ended: 2);
    final kept = file('log-0.txt').readAsStringSync();
    log.trim();
    expect(left(), {'log-1.txt'});
    expect(file('log-1.txt').readAsStringSync(), kept,
        reason: 'what was written last week is still there to send');
    log.add('t', 'today');
    expect(log.export()!.readAsStringSync(), allOf(startsWith(kept), contains('today')));

    write('log-1.txt', began: 20, ended: 8);
    file('log-0.txt').writeAsStringSync('not a line of ours');
    log.trim();
    expect(left(), {'log-0.txt', 'vartalap-log.txt'});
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
