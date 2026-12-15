import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vartalap/screens/chats/connection_banner.dart';
import 'package:vartalap/services/crash_reports.dart';
import 'package:vartalap/services/tester_log.dart';
import 'package:vartalap_transport/vartalap_transport.dart';

void main() {
  test('each way the socket fails reads as its cause', () {
    String title(Object e) => describeConnectError(e).title;
    expect(
        title(const WebSocketException(
            "Connection to 'https://x/wss#' was not upgraded to websocket",
            403)),
        'Vartalap is blocked on this network');
    expect(title(const WebSocketException('', 522)),
        "Vartalap's server isn't answering");
    expect(title(const WebSocketException('', 404)), "Vartalap can't connect");
    expect(title(const HandshakeException('CERTIFICATE_VERIFY_FAILED')),
        'Secure connection blocked');
    expect(title(const SocketException("Failed host lookup: 'x'")),
        "Can't find Vartalap's server");
    expect(title(const SocketException('Connection refused')),
        "Can't reach Vartalap's server");
    expect(title(TimeoutException('20 s')), "Can't reach Vartalap's server");
    expect(title(StateError('?')), "Vartalap can't connect");

    final technical =
        describeConnectError(StateError('accesskey.eyJhbGc secret')).technical;
    expect(technical, isNot(contains('eyJhbGc')));
  });

  testWidgets('Report asks where in the app and puts the answer in the mail',
      (tester) async {
    final mails = <Map<String, String>>[];
    CrashReports.instance =
        CrashReports(Directory.systemTemp, build: '3.2.0+101')
          ..device = (() async => <String, String>{})
          ..handOff = (method, mail) async {
            mails.add(mail);
            return true;
          };
    addTearDown(() => CrashReports.instance = null);
    final ws = WsTransport(
      endpoint: Uri.parse('wss://example.invalid/wss'),
      auth: AuthClient(baseUrl: Uri.parse('https://example.invalid')),
    )..failure = (
        error: const SocketException("Failed host lookup: 'example.invalid'"),
        count: 3,
        since: DateTime.utc(2026, 12, 15),
      );
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: ConnectionBanner(ws: ws, rest: null))));

    await tester.tap(find.text('Details'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Report'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Hotel'));
    await tester.pump(const Duration(seconds: 3)); // the network read's cap

    final body = mails.single['body']!;
    expect(body, contains('Where: Hotel'));
    expect(body, contains('Network: '));
    expect(body, contains('3 failed attempts since 2026-12-15'));
    expect(body, isNot(contains('Where were you')),
        reason: 'nothing left in the mail to fill in');
  });

  testWidgets("a skipped question still sends, with a tester's log attached",
      (tester) async {
    final sent = <(String, Map<String, String>)>[];
    final dir = Directory.systemTemp.createTempSync('banner_test');
    CrashReports.instance = CrashReports(dir, build: '3.2.0+101')
      ..device = (() async => <String, String>{})
      ..handOff = (method, mail) async {
        sent.add((method, mail));
        return true;
      };
    TesterLog.instance = TesterLog(dir)
      ..enabled.value = true
      ..add('ws', 'disconnected');
    addTearDown(() {
      CrashReports.instance = null;
      TesterLog.instance = null;
      dir.deleteSync(recursive: true);
    });
    final ws = WsTransport(
      endpoint: Uri.parse('wss://example.invalid/wss'),
      auth: AuthClient(baseUrl: Uri.parse('https://example.invalid')),
    )..failure = (
        error: const SocketException("Failed host lookup: 'example.invalid'"),
        count: 3,
        since: DateTime.utc(2026, 12, 15),
      );
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: ConnectionBanner(ws: ws, rest: null))));

    await tester.tap(find.text('Details'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Report'));
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(5, 5)); // beside the question
    await tester.pump(const Duration(seconds: 3));

    final (method, mail) = sent.single;
    expect(method, 'emailFile');
    expect(mail['body'], contains('Where: not answered'));
    expect(File(mail['file']!).readAsStringSync(), contains('disconnected'));
  });
}
