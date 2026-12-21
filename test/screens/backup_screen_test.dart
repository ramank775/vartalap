/// Chat backup's screens (decision 344), over a [ChatBackup] that only
/// remembers what it was asked.
library vartalap.screens.backup_screen_test;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vartalap/screens/settings/backup.dart';
import 'package:vartalap/services/chat_backup.dart';

void main() {
  const place = (
    uri: 'content://cloud/1',
    name: 'Vartalap chats',
    place: 'Drive',
    bytes: 100,
    onPhone: false,
    kept: true
  );
  late _Backup backup;
  setUp(() => backup = _Backup());

  Future<void> show(WidgetTester tester, Widget home) async {
    await tester.pumpWidget(MaterialApp(home: home));
    await tester.pumpAndSettle();
  }

  testWidgets('turned on with a password typed twice, then backed up',
      (tester) async {
    backup.picks = place;
    await show(tester, BackupPage(backup: backup));
    await tester.tap(find.text('Turn on backup'));
    await tester.pumpAndSettle();

    Future<void> type(String text, TextInputAction action) async {
      tester.testTextInput.enterText(text);
      await tester.testTextInput.receiveAction(action);
      await tester.pumpAndSettle();
    }

    await type('short', TextInputAction.next);
    await type('short', TextInputAction.done);
    expect(find.text('At least 8 characters'), findsOneWidget);
    await tester.tap(find.byType(TextField).first);
    await type('correct horse', TextInputAction.next);
    await type('correct house', TextInputAction.done);
    expect(find.text('The two are not the same'), findsOneWidget);
    await type('correct horse', TextInputAction.done);

    expect(find.textContaining('5.0 MB of them are on this phone.'),
        findsOneWidget);
    await tester.tap(find.text('Include them'));
    await tester.pumpAndSettle();
    expect(backup.did, ['turnOn correct horse with media', 'run']);
    expect(find.textContaining('Last backup'), findsOneWidget);
    expect(find.text('Drive · Vartalap chats'), findsOneWidget);
    expect(find.text('Your chats are backed up'), findsOneWidget);
  });

  testWidgets('backing out of the photos question turns nothing on',
      (tester) async {
    backup.picks = place;
    await show(tester, BackupPage(backup: backup));
    await tester.tap(find.text('Turn on backup'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, 'correct horse');
    await tester.enterText(find.byType(TextField).last, 'correct horse');
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    await tester.tapAt(Offset.zero); // outside the dialog
    await tester.pumpAndSettle();
    expect(backup.did, isEmpty);
    expect(find.text('Turn on backup'), findsOneWidget);
  });

  testWidgets("how often is the user's to choose", (tester) async {
    backup.config.value = const BackupConfig(
        uri: 'content://a',
        name: 'old',
        media: true,
        days: 7,
        mobileData: false,
        lastMs: 1);
    await show(tester, BackupPage(backup: backup));
    expect(find.text('Every week, on Wi-Fi'), findsOneWidget);
    await tester.tap(find.text('Back up'));
    await tester.pumpAndSettle();
    expect(find.byType(RadioListTile<int>), findsNWidgets(4));
    await tester.tap(find.text('Only when I tap Back up now'));
    await tester.pumpAndSettle();
    expect(backup.did, ['days 0']);
    expect(find.text('Only when you tap Back up now'), findsOneWidget);

    await tester.tap(find.text('Use mobile data'));
    await tester.pumpAndSettle();
    expect(backup.did, ['days 0', 'mobile data true']);
    expect(find.text('When there is no Wi-Fi'), findsOneWidget);
  });

  testWidgets('a place it cannot come back to is refused', (tester) async {
    backup.picks = (
      uri: place.uri,
      name: place.name,
      place: place.place,
      bytes: null,
      onPhone: false,
      kept: false
    );
    backup.config.value = BackupConfig(uri: 'content://a', name: 'old');
    await show(tester, BackupPage(backup: backup));
    await tester.tap(find.text('Where it is kept'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Choose another'), findsOneWidget);
    expect(backup.did, isEmpty);
  });

  testWidgets('a failure is shown where it can be put right', (tester) async {
    backup.config.value =
        const BackupConfig(uri: 'content://a', name: 'old', failed: 'gone');
    await show(tester, BackupPage(backup: backup));
    expect(
        find.textContaining('Choose where to keep it again'), findsOneWidget);

    await show(tester, Scaffold(body: BackupBanner(backup: backup)));
    expect(find.text('Your chats are not being backed up'), findsOneWidget);
    backup.config.value = BackupConfig(
        uri: 'content://a',
        name: 'old',
        failed: 'gone',
        lastMs: DateTime.now().millisecondsSinceEpoch);
    await tester.pump();
    expect(find.text('Your chats are not being backed up'), findsNothing,
        reason: 'it worked a moment ago; it may again');
  });

  testWidgets('a new phone: the wrong password, the right one, its chats',
      (tester) async {
    backup.picks = place;
    var done = 0;
    await show(
        tester, RestoreOfferScreen(backup: backup, onDone: () => done++));
    await tester.tap(find.text('Choose backup file'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'wrong');
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    expect(find.text("That isn't its password"), findsOneWidget);
    expect(done, 0);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Start without it'));
    expect(done, 1);
  });
}

class _Backup implements ChatBackup {
  final did = <String>[];
  BackupPlace? picks;

  @override
  final config = ValueNotifier<BackupConfig?>(null);
  @override
  final progress = ValueNotifier<double?>(null);

  @override
  Future<BackupPlace?> pickNew() async => picks;
  @override
  Future<BackupPlace?> pickExisting() async => picks;
  @override
  Future<(Map<String, String>, int)> mediaFiles() async =>
      (<String, String>{}, 5 << 20);

  @override
  Future<void> turnOn(String password, BackupPlace place,
      {bool media = false}) async {
    did.add('turnOn $password${media ? ' with media' : ''}');
    config.value =
        BackupConfig(uri: place.uri, name: place.name, place: place.place);
  }

  @override
  Future<void> setDays(int days) async {
    did.add('days $days');
    final c = config.value!;
    config.value = BackupConfig(
        uri: c.uri,
        name: c.name,
        media: c.media,
        days: days,
        mobileData: c.mobileData,
        lastMs: c.lastMs);
  }

  @override
  Future<void> setMobileData(bool on) async {
    did.add('mobile data $on');
    final c = config.value!;
    config.value = BackupConfig(
        uri: c.uri,
        name: c.name,
        media: c.media,
        days: c.days,
        mobileData: on,
        lastMs: c.lastMs);
  }

  @override
  Future<void> run({bool keepScreenOn = true}) async {
    did.add('run');
    final c = config.value!;
    config.value = BackupConfig(
        uri: c.uri, name: c.name, place: c.place, lastMs: 1, lastBytes: 2048);
  }

  @override
  Future<OpenedBackup> open(BackupPlace place, String password) async =>
      throw const WrongPassword();

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}
