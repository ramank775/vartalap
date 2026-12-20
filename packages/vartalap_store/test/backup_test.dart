import 'dart:io';

import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:test/test.dart';
import 'package:vartalap_store/vartalap_store.dart';

/// Decision 344: what a chat backup holds, and its way onto a new phone.
void main() {
  const me = 'u-self', asha = 'u-asha', dm = 'd-1', trip = 'g-trip', old = 'g-old';
  late Directory dir;
  late ChatStore phone;
  String file([String name = 'chats.db']) => '${dir.path}/$name';

  Future<ChatStore> open() async {
    final s = await ChatStore.open(path: inMemoryDatabasePath, selfUserId: me);
    addTearDown(s.close);
    return s;
  }

  Future<void> channel(ChatStore s, String id, List<String> members,
      {String kind = 'group'}) async {
    await s.insertChannel(
        channelId: id, kind: kind, ownerUserId: me, createdAt: 1, name: id);
    for (final m in members) {
      await s.insertChannelMember(
          channelId: id, userId: m, role: 'member', joinedAt: 1);
    }
  }

  Future<void> message(ChatStore s, String id, String channel, int at,
          {String author = asha, int? timerSec, String? type}) =>
      s.applyInboundMessage(
        localUserId: me,
        channelId: channel,
        opId: 'op-$id',
        messageId: id,
        senderUserId: author,
        body: 'body $id',
        contentType: type,
        attachments: null,
        forwardSource: null,
        replyToMessageId: null,
        clientTimestampMs: at,
        serverTimestampMs: at,
        nowMs: at,
        timerSec: timerSec,
      );

  Future<int> merge(ChatStore into, {Set<String>? groups = const {trip}}) =>
      into.mergeBackup(file(), selfUserId: me, serverGroups: groups, nowMs: 99);

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('vartalap_backup');
    addTearDown(() => dir.deleteSync(recursive: true));
    phone = await open();
    await channel(phone, dm, [me, asha], kind: 'one_to_one');
    await channel(phone, trip, [me, asha, 'u-left-since']);
    await channel(phone, old, [me, asha]);
    await message(phone, 'm1', dm, 10);
    await message(phone, 'm2', dm, 20, author: me);
    await message(phone, 'm3', trip, 30);
    await message(phone, 'm4', old, 40);
    await phone.applyInboundReactionAdd(
        channelId: dm,
        opId: 'op-r',
        messageId: 'm1',
        senderUserId: asha,
        emoji: '👍',
        serverTimestampMs: 21,
        nowMs: 21);
    await phone.setChannelPinned(trip, true);
    await phone.upsertContact(userId: asha, username: 'asha', nowMs: 1);
    await phone.setContactBookName(asha, 'Asha Didi');
    await phone.db.insert('labels', {'name': 'Cousins'});
    final labels = await phone.fetchLabels();
    for (final l in labels.where((l) => l.name != 'Friends')) {
      await phone.db.insert(
          'label_members', {'label_id': l.labelId, 'user_id': asha});
    }
  });

  test('a new phone gets the chats, as they were', () async {
    await phone.writeBackup(file());
    final fresh = await open();
    // what signing in brings: our groups, with the server's roster
    await channel(fresh, trip, [me, asha, 'u-new']);

    expect(await merge(fresh), 4);

    final list = await fresh.fetchChannelList();
    expect([for (final c in list) c.channelId], [trip, old, dm],
        reason: 'pinned first, then by the last message');
    final chat = await fresh.fetchChannelMessages(dm);
    expect([for (final m in chat) m.body], ['body m2', 'body m1']);
    expect(chat.last.reactions.single.emoji, '👍');
    expect((await fresh.fetchContacts()).single.displayLabel, 'Asha Didi');
    expect({
      for (final l in await fresh.fetchLabels()) l.name: l.userIds
    }, {
      'Family': {asha},
      'Friends': <String>{},
      'Close': {asha},
      'Cousins': {asha},
    });
    expect({
      for (final m in await fresh.fetchChannelMembers(trip)) m.userId
    }, {me, asha, 'u-new'}, reason: "the server's roster, not the old one");
  });

  test('a group left since the backup is there to read only', () async {
    await phone.writeBackup(file());
    Future<bool> inOld(Set<String>? groups) async {
      final fresh = await open();
      await merge(fresh, groups: groups);
      expect(await fresh.fetchChannelMessages(old), hasLength(1));
      return (await fresh.fetchChannelMembers(old)).any((m) => m.userId == me);
    }

    expect(await inOld({trip}), isFalse);
    expect(await inOld(null), isTrue, reason: 'the server was not asked');
  });

  test('onto a phone with chats: adds, changes nothing, and once', () async {
    await phone.writeBackup(file());
    await message(phone, 'm5', dm, 50);
    await phone.deleteMessagesLocal(['m1']);
    await phone.setContactBookName(asha, 'Asha');
    expect(await merge(phone, groups: {trip, old}), 1, reason: 'm1 is back');
    expect(await merge(phone, groups: {trip, old}), 0);
    expect([
      for (final m in await phone.fetchChannelMessages(dm)) m.messageId
    ], ['m5', 'm2', 'm1']);
    expect((await phone.fetchContacts()).single.displayLabel, 'Asha');
    expect(await phone.db.query('reactions'), hasLength(1));
    expect(await phone.db.query('labels'), hasLength(4));
  });

  test('holds no key, queue or promise: only the tables it names', () async {
    await phone.db.execute('CREATE TABLE e2ee_records (secret TEXT)');
    await phone.db.insert('e2ee_records', {'secret': 'ratchet-secret'});
    await message(phone, 'timed', dm, 60, timerSec: 3600);
    await message(phone, 'sealed', dm, 61, type: kUndecryptedType);
    await phone.db.update('messages', {'server_timestamp_ms': null},
        where: "message_id = 'm2'"); // still in the queue
    await phone.db.insert('connections', {'user_id': asha});
    await phone.writeBackup(file());
    expect(dir.listSync(), hasLength(1), reason: 'all of it in the one file');

    final raw = await databaseFactoryFfi.openDatabase(file());
    addTearDown(raw.close);
    final filled = <Object?>{};
    for (final t in await raw.query('sqlite_master', where: "type = 'table'")) {
      if ((await raw.query(t['name'] as String)).isNotEmpty) {
        filled.add(t['name']);
      }
    }
    expect(filled.difference({'sqlite_sequence'}), {
      'channels', 'channel_members', 'messages', 'reactions', 'contacts', //
      'labels', 'label_members',
    });
    expect({
      for (final m in await raw.query('messages')) m['message_id']
    }, {'m1', 'm3', 'm4'});
    expect(String.fromCharCodes(File(file()).readAsBytesSync()),
        isNot(contains('ratchet-secret')));
  });

  test("an older app's backup goes through its database's upgrade", () async {
    await phone.writeBackup(file());
    final raw = await databaseFactoryFfi.openDatabase(file());
    await raw.execute('ALTER TABLE channels DROP COLUMN local_cut_ms');
    await raw.execute('ALTER TABLE messages DROP COLUMN link_preview');
    await raw.execute('PRAGMA user_version = 13');
    await raw.close();
    expect(await merge(await open()), 4);
  });
}
