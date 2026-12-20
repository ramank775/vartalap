part of 'chat_store.dart';

/// A chat backup's database (decision 344): the chats and what belongs to
/// them, by name, so nothing added to the account's file later ends up in a
/// backup unasked. Left out on purpose: the encryption records (two phones
/// must never share them), the queue of unsent work and the server's
/// mirrors, which a new phone gets afresh.
extension BackupStore on ChatStore {
  /// Table by table, the rows of `t` that go. A message that never reached
  /// the server has no op left to send it, one that would not decrypt gets
  /// no re-send on another phone, and a timed one was promised to go
  /// (decision 222).
  static const _tables = {
    'channels': '',
    'channel_members': '',
    'messages': 'WHERE $_kept',
    'reactions': 'WHERE $_ofKept',
    'message_versions': 'WHERE $_ofKept',
    'event_rsvps': 'WHERE $_ofKept',
    'receipt_marks': '',
    'contacts': '',
    'labels': '',
    'label_members': '',
  };
  static const _kept = "t.server_timestamp_ms IS NOT NULL "
      "AND t.timer_sec IS NULL AND t.content_type IS NOT '$kUndecryptedType'";
  static const _ofKept =
      't.message_id IN (SELECT message_id FROM bk.messages)';

  /// Writes the backup's database to [path], a new file: an account's
  /// database like any other, so an app years from now upgrades it as one.
  /// Returns how many messages it holds.
  Future<int> writeBackup(String path) async {
    var messages = 0;
    await (await ChatStore.open(path: path)).close();
    await _attached(path, (txn) async {
      await txn.execute('DELETE FROM bk.labels'); // what a new one starts with
      for (final MapEntry(key: table, value: where) in _tables.entries) {
        final c = await _columns(txn, table);
        await txn.execute(
            'INSERT INTO bk.$table ($c) SELECT $c FROM main.$table t $where');
      }
      messages = (await txn.rawQuery('SELECT COUNT(*) AS n FROM bk.messages'))
          .single['n'] as int;
    });
    return messages;
  }

  static Future<String> _columns(Transaction txn, String table) async => [
        for (final c in await txn.rawQuery('PRAGMA bk.table_info($table)'))
          c['name'] as String
      ].join(', ');

  /// Attachments of the messages [writeBackup] takes, each a `ChatPayload`.
  Future<List<({String channelId, List<int> attachments})>>
      backupAttachments() async => [
            for (final r in await db.rawQuery('SELECT channel_id, attachments '
                'FROM messages t WHERE $_kept AND attachments IS NOT NULL'))
              (
                channelId: r['channel_id'] as String,
                attachments: r['attachments'] as List<int>,
              )
          ];

  /// Adds what the backup at [path] has and this phone does not; nothing
  /// here is changed or lost, and doing it twice adds nothing twice.
  /// [serverGroups]: the groups the server says we are in (they are here
  /// already); one only the backup knows we have left since, so it is kept
  /// to read. Null when the server could not be asked. Returns how many
  /// messages were added.
  Future<int> mergeBackup(
    String path, {
    required String selfUserId,
    required Set<String>? serverGroups,
    required int nowMs,
  }) async {
    // An older app's backup is upgraded here.
    await (await ChatStore.open(path: path)).close();
    var added = 0;
    await _attached(path, (txn) async {
      Future<void> copy(String table,
          {String where = 'true', String orElse = 'DO NOTHING'}) async {
        final c = await _columns(txn, table);
        await txn.execute('INSERT INTO main.$table ($c) '
            'SELECT $c FROM bk.$table t WHERE $where ON CONFLICT $orElse');
      }

      const here = 't.message_id IN (SELECT message_id FROM main.messages)';
      await copy('channels', orElse: '''
        (channel_id) DO UPDATE SET
          pinned = MAX(pinned, excluded.pinned),
          muted_until_ms = COALESCE(muted_until_ms, excluded.muted_until_ms),
          last_activity_ms = MAX(last_activity_ms, excluded.last_activity_ms),
          local_cut_ms = COALESCE(
            MAX(local_cut_ms, excluded.local_cut_ms),
            local_cut_ms, excluded.local_cut_ms)''');
      // A group already here has the server's roster: the backup's is older.
      await copy('channel_members',
          where: 'NOT EXISTS (SELECT 1 FROM main.channel_members m '
              'WHERE m.channel_id = t.channel_id)');
      if (serverGroups != null) {
        for (final g in await txn.rawQuery(
            "SELECT channel_id FROM bk.channels WHERE kind = 'group'")) {
          if (serverGroups.contains(g['channel_id'])) continue;
          await txn.rawUpdate(
              'UPDATE main.channel_members SET removed_at = ? '
              'WHERE channel_id = ? AND user_id = ? AND removed_at IS NULL',
              [nowMs, g['channel_id'], selfUserId]);
        }
      }
      await copy('messages');
      added = (await txn.rawQuery('SELECT changes() AS n')).single['n'] as int;
      await copy('reactions', where: here);
      await copy('event_rsvps', where: here);
      await copy('message_versions',
          where: '$here AND NOT EXISTS (SELECT 1 FROM main.message_versions v '
              'WHERE v.message_id = t.message_id '
              'AND v.made_at_ms = t.made_at_ms)');
      await copy('receipt_marks',
          where: 'NOT EXISTS (SELECT 1 FROM main.receipt_marks r '
              'WHERE r.channel_id = t.channel_id AND r.user_id = t.user_id '
              'AND r.read = t.read AND r.up_to = t.up_to)');
      await copy('contacts', orElse: '''
        (user_id) DO UPDATE SET contact_book_name =
          COALESCE(contact_book_name, excluded.contact_book_name)''');
      // By name: each phone numbers its own, and starts with the same three.
      await txn.execute('INSERT INTO main.labels (name) '
          'SELECT DISTINCT name FROM bk.labels '
          'WHERE name NOT IN (SELECT name FROM main.labels)');
      await txn.execute('INSERT OR IGNORE INTO main.label_members '
          'SELECT l.label_id, m.user_id FROM bk.label_members m '
          'JOIN bk.labels b ON b.label_id = m.label_id '
          'JOIN main.labels l ON l.name = b.name');
      await txn.execute('''
        UPDATE main.channels SET last_message_id = COALESCE(
          (SELECT message_id FROM main.messages m
            WHERE m.channel_id = channels.channel_id
            ORDER BY $_newestFirst LIMIT 1), last_message_id)''');
    });
    _notify(_tables.keys.toSet());
    return added;
  }

  /// [work] in one transaction with the file at [path] as `bk`.
  Future<void> _attached(
      String path, Future<void> Function(Transaction txn) work) async {
    await db.execute('ATTACH DATABASE ? AS bk', [path]);
    try {
      await db.transaction(work);
    } finally {
      await db.execute('DETACH DATABASE bk');
    }
  }
}
