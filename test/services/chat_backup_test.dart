/// Chat backup (decision 344) above the file: ChatBackup.kt is stood in for
/// here, and tested for real on a phone in integration_test/backup_test.dart.
library vartalap.services.chat_backup_test;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:vartalap/services/asset_cache.dart';
import 'package:vartalap/services/chat_backup.dart';
import 'package:vartalap_proto/vartalap_proto.dart' as pb;
import 'package:vartalap_store/vartalap_store.dart';

const me = 'aaaaaaaaa', asha = 'bbbbbbbbb', dm = 'd-1';
const channel = MethodChannel('vartalap/backup');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(sqfliteFfiInit);
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late Directory dir;
  late Map<String, Map<Object?, Object?>> disk;
  late List<String> calls;
  String? fails;
  late DateTime now;
  late bool wifi;

  Directory assets(String phone) => Directory('${dir.path}/$phone/assets');
  void usePhone(String phone) =>
      AssetCache.dirProvider = () async => assets(phone);

  Future<ChatStore> openStore() async {
    final s = await ChatStore.open(path: inMemoryDatabasePath, selfUserId: me);
    addTearDown(s.close);
    return s;
  }

  ChatBackup backupOf(ChatStore store, {String user = me, _Keys? keys}) =>
      ChatBackup(
        userId: user,
        store: store,
        serverGroups: () async => const {},
        storage: keys ?? _Keys(),
        now: () => now,
        onWifi: () async => wifi,
      );

  Future<void> message(ChatStore s, String id, int at, {String? url}) =>
      s.applyInboundMessage(
        localUserId: me,
        channelId: dm,
        opId: 'op-$id',
        messageId: id,
        senderUserId: asha,
        body: id,
        contentType: null,
        attachments: url == null
            ? null
            : pb.ChatPayload(attachments: [pb.Attachment(url: url)])
                .writeToBuffer(),
        forwardSource: null,
        replyToMessageId: null,
        clientTimestampMs: at,
        serverTimestampMs: at,
        nowMs: at,
      );

  const place = (
    uri: 'content://cloud/1',
    name: 'Vartalap chats',
    place: 'Drive',
    bytes: 100,
    onPhone: false,
    kept: true
  );

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    dir = Directory.systemTemp.createTempSync('chat_backup_test');
    addTearDown(() => dir.deleteSync(recursive: true));
    final was = AssetCache.dirProvider;
    addTearDown(() => AssetCache.dirProvider = was);
    usePhone('old');
    disk = {};
    calls = [];
    fails = null;
    now = DateTime(2026, 12, 20, 22);
    wifi = true;
    messenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'),
        (_) async => dir.path);
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      if (call.method == 'create') calls.add(call.arguments as String);
      if (call.arguments is! Map) return null;
      final a = call.arguments as Map<Object?, Object?>;
      switch (call.method) {
        case 'scrypt':
          if (a['n'] != 1 << 15) throw PlatformException(code: 'failed');
          return Uint8List.fromList(sha256.convert(
              [...a['password'] as List<int>, ...a['salt'] as List<int>]).bytes);
        case 'write':
          if (fails != null) throw PlatformException(code: fails!);
          disk[a['uri'] as String] = {
            ...a,
            'db': File(a['chats'] as String).readAsBytesSync(),
          };
          return 1234;
        case 'header':
          return disk[a['uri']]?['header'] ??
              (throw PlatformException(code: 'gone'));
        case 'manifest' || 'read':
          final file = disk[a['uri']]!;
          if ('${a['key']}' != '${file['key']}') {
            throw PlatformException(code: 'damaged');
          }
          if (call.method == 'manifest') {
            return utf8.encode(file['manifest'] as String);
          }
          File(a['chats'] as String).writeAsBytesSync(file['db'] as List<int>);
          return 0;
      }
      return null;
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  Future<ChatStore> phoneWithChats() async {
    final s = await openStore();
    await s.insertChannel(
        channelId: dm, kind: 'one_to_one', ownerUserId: me, createdAt: 1);
    await message(s, 'm1', 10);
    await message(s, 'm2', 20, url: 'f1#AAAA');
    await message(s, 'm3', 30, url: 'f2#AAAA'); // never downloaded
    File('${assets('old').path}/f1')
      ..createSync(recursive: true)
      ..writeAsBytesSync(List.filled(500, 1));
    return s;
  }

  test('from one phone to the next, which goes on backing up as the old did',
      () async {
    final old = backupOf(await phoneWithChats());
    await old.turnOn('correct horse', place, media: true);
    await old.setDays(30);
    await old.setMobileData(true);
    await old.run();
    expect(old.config.value!.lastBytes, 1234);
    expect(disk[place.uri]!['files'],
        {'media/f1': '${assets('old').path}/f1'});
    expect(jsonEncode(disk[place.uri]!['manifest']),
        isNot(contains('correct horse')));
    expect(dir.listSync().whereType<File>(), isEmpty,
        reason: 'the plain copy does not stay behind');

    usePhone('new');
    final store = await openStore();
    final fresh = backupOf(store);
    await expectLater(
        fresh.open(place, 'wrong horse'), throwsA(isA<WrongPassword>()));
    final opened = await fresh.open(place, 'correct horse');
    expect((opened.messages, opened.files, opened.made), (3, 1, now));
    expect(await fresh.restore(opened), 3);
    expect(await store.fetchChannelMessages(dm), hasLength(3));

    final c = fresh.config.value!;
    expect((c.uri, c.media, c.days, c.mobileData, c.failed),
        (place.uri, true, 30, true, null));
    await fresh.run();
    expect(
        (await backupOf(await openStore()).open(place, 'correct horse'))
            .messages,
        3,
        reason: 'the same password still opens it');
  });

  test('a backup of another account, a newer app, or no backup at all',
      () async {
    final store = await phoneWithChats();
    final mine = backupOf(store);
    await mine.turnOn('correct horse', place);
    await mine.run();
    Matcher says(String text) => throwsA(isA<BackupException>()
        .having((e) => e.message, 'message', contains(text)));

    await expectLater(backupOf(store, user: asha).open(place, 'correct horse'),
        says('another account'));
    final file = disk[place.uri]!;
    file['manifest'] = (file['manifest'] as String)
        .replaceFirst('"schema":$schemaVersion', '"schema":${schemaVersion + 1}');
    await expectLater(
        mine.open(place, 'correct horse'), says('Update Vartalap'));
    file['header'] = Uint8List(75);
    await expectLater(
        mine.open(place, 'correct horse'), says("isn't a Vartalap backup"));
    disk.clear();
    await expectLater(mine.open(place, 'correct horse'), says('Pick it again'));
  });

  test('by itself as often as the user chose, photos only on Wi-Fi', () async {
    final b = backupOf(await phoneWithChats());
    Future<int> runs() async {
      calls.clear();
      await b.runIfDue();
      return calls.where((c) => c == 'write').length;
    }

    expect(await runs(), 0, reason: 'off');
    await b.turnOn('correct horse', place);
    expect(await runs(), 1);
    expect(await runs(), 0);
    now = now.add(const Duration(hours: 25));
    expect(await runs(), 1);

    await b.setMedia(true);
    expect(b.config.value!.days, 1, reason: 'the schedule stays as it was');
    now = now.add(const Duration(hours: 25));
    wifi = false;
    expect(await runs(), 0, reason: 'photos came in: mobile data went off');
    wifi = true;
    expect(await runs(), 1);
    await b.setMobileData(true);
    now = now.add(const Duration(hours: 25));
    wifi = false;
    expect(await runs(), 1, reason: 'the user let it use mobile data');
    wifi = true;

    await b.setDays(7);
    now = now.add(const Duration(days: 2));
    expect(await runs(), 0);
    now = now.add(const Duration(days: 6));
    expect(await runs(), 1);

    await b.setDays(0);
    fails = 'gone';
    now = now.add(const Duration(days: 100));
    expect(await runs(), 0, reason: 'only when the user taps');
    await expectLater(b.run(), throwsA(anything));
    expect(b.config.value!.overdue(now.millisecondsSinceEpoch), isFalse,
        reason: 'they saw it fail; no word on the chat list');

    final photos = backupOf(await phoneWithChats());
    await photos.turnOn('correct horse', place, media: true);
    expect(photos.config.value!.days, 7, reason: 'photos start weekly');
  });

  test('one that fails says why, keeps the last, and is tried again', () async {
    final b = backupOf(await phoneWithChats());
    await b.turnOn('correct horse', place);
    await b.run();
    final last = b.config.value!.lastMs;
    fails = 'gone';
    now = now.add(const Duration(days: 2));
    await b.runIfDue();
    expect((b.config.value!.failed, b.config.value!.lastMs), ('gone', last));
    expect(b.config.value!.overdue(now.millisecondsSinceEpoch), isFalse);
    calls.clear();
    await b.runIfDue();
    expect(calls, isEmpty, reason: 'not at every look at the app');
    now = now.add(const Duration(days: 2));
    expect(b.config.value!.overdue(now.millisecondsSinceEpoch), isTrue);
    fails = null;
    await b.runIfDue();
    expect(b.config.value!.failed, isNull);
  });

  test('the file it suggests is named for when it is made', () async {
    now = DateTime(2026, 12, 23, 9, 5);
    await backupOf(await openStore()).pickNew();
    expect(calls,
        ['create', 'Vartalap chats 2026-12-23 09.05.vartalapbackup']);
  });

  test('it is remembered, and turning it off forgets the password', () async {
    final store = await phoneWithChats();
    final keys = _Keys();
    await backupOf(store, keys: keys).turnOn('correct horse', place);
    expect(keys.kept.values.join(), isNot(contains('correct horse')));
    final again = backupOf(store, keys: keys);
    await again.load();
    expect(again.config.value!.place, 'Drive');
    await again.run();
    await again.turnOff();
    expect(keys.kept, isEmpty);
    final off = backupOf(store, keys: keys);
    await off.load();
    expect(off.config.value, isNull);
    expect(disk, isNotEmpty, reason: 'the file is the user\'s');
  });

  test("an imported chat's files are found in another build's folder",
      () async {
    final old = await phoneWithChats();
    final path = '${assets('old').path}/imported/$me/$dm/IMG-1.jpg';
    File(path)
      ..createSync(recursive: true)
      ..writeAsBytesSync([1, 2]);
    await old.importMessages(dm, [
      MessageRow(
        messageId: 'i1',
        channelId: dm,
        authorUserId: asha,
        body: '',
        contentType: 'image/jpeg',
        replyToMessageId: null,
        clientTimestampMs: 5,
        serverTimestampMs: 5,
        state: MessageState.imported,
        stateUpdatedAt: 5,
        isEdited: false,
        lastEditMs: null,
        tombstoned: false,
        tombstonePendingUntil: null,
        attachments:
            pb.ChatPayload(attachments: [pb.Attachment(url: path)])
                .writeToBuffer(),
      ),
    ]);
    final b = backupOf(old);
    await b.turnOn('correct horse', place, media: true);
    await b.run();
    expect((disk[place.uri]!['files'] as Map).keys,
        {'media/f1', 'imported/$dm/IMG-1.jpg'});

    usePhone('new');
    final store = await openStore();
    final fresh = backupOf(store);
    await fresh.restore(await fresh.open(place, 'correct horse'));
    final row = (await store.fetchMessage('i1'))!;
    expect(
        pb.ChatPayload.fromBuffer(row.attachments!).attachments.single.url,
        '${assets('new').path}/imported/$me/$dm/IMG-1.jpg');
  });
}

class _Keys implements FlutterSecureStorage {
  final kept = <String, String>{};

  @override
  dynamic noSuchMethod(Invocation i) {
    final key = i.namedArguments[#key] as String;
    switch (i.memberName) {
      case #write:
        kept[key] = i.namedArguments[#value] as String;
      case #delete:
        kept.remove(key);
    }
    return Future<String?>.value(i.memberName == #read ? kept[key] : null);
  }
}
