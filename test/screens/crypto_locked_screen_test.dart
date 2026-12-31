import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common/src/exception.dart'
    show DatabaseException, SqfliteDatabaseException;
import 'package:vartalap/screens/startup/crypto_locked.dart';
import 'package:vartalap/services/crash_reports.dart';

void main() {
  testWidgets('Try again retries; Reset asks first, then resets',
      (tester) async {
    var retries = 0;
    var resets = 0;
    await tester.pumpWidget(MaterialApp(
      home: CryptoLockedScreen(
        onRetry: () async => retries++,
        onReset: () async => resets++,
      ),
    ));

    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();
    expect(retries, 1);

    await tester.tap(find.text('Reset encryption'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(resets, 0);

    await tester.tap(find.text('Reset encryption'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, 'Reset'));
    await tester.pumpAndSettle();
    expect(resets, 1);
  });

  testWidgets('a database that did not open: says why, retries, and reports '
      'without the message, which can quote a chat', (tester) async {
    final dir = Directory.systemTemp.createTempSync('crypto_locked_test');
    addTearDown(() => dir.deleteSync(recursive: true));
    final mails = <Map<String, String>>[];
    var emailApp = true;
    CrashReports.instance = CrashReports(dir, build: '3.3.1+108')
      ..device = (() async => {'android': '17', 'model': 'Pixel'})
      ..handOff = ((method, mail) async {
        if (emailApp) mails.add(mail);
        return emailApp;
      });
    addTearDown(() => CrashReports.instance = null);

    // a small phone with a large font: the test fails on an overflow
    tester.view.physicalSize = const Size(320, 480);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 1.5;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    var retries = 0;
    Future<void> show(Object error) => tester.pumpWidget(MaterialApp(
          home: CryptoLockedScreen(
            onRetry: () async => retries++,
            failure: (
              userId: 'a11ce0001',
              error: error,
              stack: StackTrace.fromString('#0 ChatStore.open'),
            ),
          ),
        ));
    DatabaseException sqlite(int code) => SqfliteDatabaseException(
        "SqliteException($code): INSERT 'hi Ravi'", null,
        resultCode: code);

    await show(sqlite(13));
    expect(find.text('Your phone is full'), findsOneWidget);
    await show(StateError('hi Ravi'));
    expect(find.text("Can't open your chats"), findsOneWidget);
    await show(sqlite(5));
    expect(find.text('Your chats are still busy'), findsOneWidget);
    expect(find.text('Reset encryption'), findsNothing);

    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();
    expect(retries, 1);

    await tester.tap(find.text('Report'));
    await tester.pumpAndSettle();
    expect(mails.single['subject'], "Vartalap can't open chats (build 108)");
    expect(mails.single['body'], contains('SQLite code 5'));
    expect(mails.single['body'], contains('ChatStore.open'));
    expect(mails.single['body'], isNot(contains('Ravi')));

    emailApp = false;
    await tester.tap(find.text('Report'));
    await tester.pumpAndSettle();
    expect(find.textContaining(kCrashReportsTo), findsOneWidget);
  });
}
