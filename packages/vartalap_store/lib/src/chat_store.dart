import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:math' show max, min;
import 'dart:typed_data';

import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'group_event.dart';
import 'schema.dart';
import 'types.dart';

part 'backup_store.dart';
part 'labels_store.dart';

/// The `op_id_seen` dedup write, guarded on the channel still being
/// local. See [ChatStore.markOpIdSeen] for why; shared verbatim with the
/// inbound writers that record it inside their own transaction.
const _markOpIdSeenSql = '''
INSERT OR IGNORE INTO op_id_seen (channel_id, op_id, seen_at)
SELECT ?, ?, ?
 WHERE EXISTS (SELECT 1 FROM channels WHERE channel_id = ?)
''';

/// SYNC_PROTOCOL §6 — a channel's messages, newest first. Every device
/// orders by `(server_timestamp_ms, message_id)`; the id is a UUIDv7 the
/// sender minted, so a timestamp tie breaks the same way everywhere. A
/// row with no server stamp yet (our own, un-ACKed) sorts above
/// everything else, by client time. `idx_messages_channel_order` is
/// built on exactly these terms.
const _newestFirst = '''
COALESCE(server_timestamp_ms, 9223372036854775807) DESC,
CASE WHEN server_timestamp_ms IS NULL THEN client_timestamp_ms END DESC,
message_id DESC''';

/// The most rows a tab of "Media, links and docs", or a search in one
/// chat, goes back.
///
/// ponytail: an imported chat can hold more; page the tabs then.
const int kChatInfoRows = 5000;

/// Decision 342: leaves out messages from another app's chat export,
/// which the other phone has never seen.
const _notImported = "message_state != 'imported'";

/// Re-point the chat-list preview (`channels.last_message_id`) of the
/// channel holding message `?` at the top of [_newestFirst]. Arrival
/// order is not channel order (a late message can land after a newer
/// one, an ACK can drop ours below a peer's), so it is derived, not set.
const _refreshLastMessageSql = '''
UPDATE channels
   SET last_message_id = (SELECT message_id FROM messages
                           WHERE channel_id = channels.channel_id
                           ORDER BY $_newestFirst LIMIT 1)
 WHERE channel_id = (SELECT channel_id FROM messages WHERE message_id = ?)
''';

/// Decision 222: keep message `?`'s body as an earlier version, written
/// when it was (its last edit, else its own time), before an edit
/// replaces it. The first `?` is our own edit's op id, null for a peer's.
const _keepVersionSql = '''
INSERT INTO message_versions (message_id, body, made_at_ms, op_id)
SELECT message_id, body,
       COALESCE(last_edit_ms, server_timestamp_ms, client_timestamp_ms), ?
  FROM messages WHERE message_id = ?
''';

/// Decision 134: someone's answer to an event, unless they gave a newer
/// one.
const _rsvpSql = '''
INSERT INTO event_rsvps (message_id, user_id, going, at_ms) VALUES (?, ?, ?, ?)
ON CONFLICT (message_id, user_id) DO UPDATE
   SET going = excluded.going, at_ms = excluded.at_ms
 WHERE excluded.at_ms >= event_rsvps.at_ms
''';

/// Growable page window for [ChatStore.watchChannelMessages].
///
/// "Load older" must not open a second live query — the chat screen
/// keeps exactly one subscription on one channel. Growing the LIMIT
/// and re-running the same query on the same subscription is the whole
/// mechanism; [grow] triggers a re-emit.
///
/// ponytail: LIMIT-growth rather than OFFSET paging. It re-reads the
/// rows already on screen, which is free at chat-history scale and
/// keeps one stream; switch to a keyset cursor if a channel ever holds
/// enough messages for the re-read to show up in a frame budget.
///
/// A jump far back ([around]) moves the page instead: it leaves out the
/// [skip] newest messages, and then grows both ways.
class MessageWindow {
  int limit;
  int skip = 0;

  /// Set by [ChatStore.watchChannelMessages] while a stream is
  /// listening. Store-internal.
  void Function()? onGrow;

  MessageWindow({this.limit = 50});

  void grow([int by = 50]) {
    limit += by;
    onGrow?.call();
  }

  /// [grow] towards the newest message.
  void growNewer([int by = 50]) {
    final more = min(by, skip);
    skip -= more;
    limit += more;
    onGrow?.call();
  }

  /// A page of [page] with the message at [index] (0: the newest) in its
  /// middle; at 0, the newest page.
  void around(int index, {int page = 50}) {
    skip = max(0, index - page ~/ 2);
    limit = page;
    onGrow?.call();
  }
}

/// sqflite runs SQLite in a worker isolate of its own, which outlives the
/// engine that started it: Android ends a background job's engine when the
/// job returns, mid-transaction or not, and the worker went on holding that
/// transaction's lock. Every write after it failed with "database is
/// locked" until the process ended, and the app stayed on its launch
/// screen. So the worker goes with its engine: SQLite's finalizers close
/// the connection, which rolls the transaction back.
final _databaseFactory =
    createDatabaseFactoryFfi(ffiInit: _endWith(Isolate.current));

/// Runs in the worker. Built out here to capture nothing but [owner].
void Function() _endWith(Isolate owner) => () {
      final gone = RawReceivePort((Object? _) => Isolate.exit());
      owner.addOnExitListener(gone.sendPort);
    };

/// v3 local store handle.
///
/// Thin wrapper over a single [Database]. Repositories hang off this to
/// perform cross-table transactions (the outbound optimistic-send path in
/// SPIKE_A_SCHEMA.md §5.3 touches `messages`, `channels`, and
/// `outbound_ops` in one BEGIN ... COMMIT block, so they must share a
/// connection).
class ChatStore {
  final Database db;

  /// Per-table change notification. Every mutating write in this class
  /// calls [_notify] for the affected tables; watchers filter by name.
  ///
  /// Hand-rolled over sqflite because (a) sqflite has no built-in
  /// `.watch()` and (b) `drift.watch()` was rejected on
  /// watch-amplification in Spike A. The contract here is deliberate:
  /// a write that touches a row in table T pokes T once; watchers
  /// re-query themselves. No row-level diffing, no attempt to filter
  /// "only emit if the watched rows changed" at the store layer —
  /// watchers handle that by applying `.distinct()` where it matters.
  final _changes = StreamController<Set<String>>.broadcast();

  ChatStore._(this.db, this.selfUserId);

  /// The account this file belongs to. A DM's peer is its member other
  /// than this one (decision 263).
  final String? selfUserId;

  /// A DM's peer: its member other than us, or us in our own notes chat.
  /// NULL for a group. Binds [selfUserId]. A contact row of our own is
  /// fine: people save themselves.
  static const _dmPeer = '''(SELECT pm.user_id FROM channel_members pm
         WHERE c.kind = 'one_to_one' AND pm.channel_id = c.channel_id
           AND pm.removed_at IS NULL
         ORDER BY pm.user_id = ? LIMIT 1)''';

  /// A DM's member when it has only one: us in our own notes chat (the
  /// pair is the same user twice). Compared with [selfUserId] in Dart.
  static const _soloMember = '''(SELECT MAX(pm.user_id)
         FROM channel_members pm WHERE c.kind = 'one_to_one'
           AND pm.channel_id = c.channel_id HAVING COUNT(*) = 1)''';

  /// Emits the set of table names touched by the most recent write.
  /// Callers typically `stream.where((tables) => tables.contains('x'))`.
  Stream<Set<String>> get tableChanges => _changes.stream;

  void _notify(Set<String> tables) {
    if (!_changes.isClosed) _changes.add(tables);
  }

  /// [tableChanges] for a write made outside these methods: a feature's
  /// own SQL on [db], or another engine's on the same file (live
  /// location's service).
  void notifyChanged(Set<String> tables) => _notify(tables);

  /// Opens (or creates) a database at [path]. Pass `inMemoryDatabasePath`
  /// for tests.
  ///
  /// `singleInstance` is off for `:memory:`. sqflite caches open helpers
  /// by path, so with it on, two `open(path: inMemoryDatabasePath)` calls
  /// in one process hand back the SAME [Database] — a test's writes leak
  /// into the next store and the first `close()` shuts the other one
  /// down. Off, every in-memory open is its own private database, which
  /// is what a test asking for an in-memory store means. File paths keep
  /// the caching: the app opens each account's database once and re-opening
  /// it should return the same handle.
  static Future<ChatStore> open({
    required String path,
    String? selfUserId,
  }) async {
    sqfliteFfiInit();
    final db = await _databaseFactory.openDatabase(
      path,
      options: OpenDatabaseOptions(
        singleInstance: path != inMemoryDatabasePath,
        version: schemaVersion,
        onConfigure: (db) async {
          for (final p in pragmas) {
            await db.execute(p);
          }
        },
        onCreate: (db, _) async {
          for (final stmt in [...ddl, ...seedLabels]) {
            await db.execute(stmt);
          }
        },
        onUpgrade: (db, from, _) async {
          if (from < 2) {
            for (final stmt in migrateV1ToV2) {
              await db.execute(stmt);
            }
          }
          if (from < 4) {
            for (final stmt in migrateV3ToV4) {
              await db.execute(stmt);
            }
          }
          // A table [ddl] has yet to create gets the column from it.
          Future<bool> has(String table) async => (await db.query(
                  'sqlite_master',
                  where: "type = 'table' AND name = ?",
                  whereArgs: [table]))
              .isNotEmpty;
          if (from < 5 && await has('outbound_ops')) {
            for (final stmt in migrateV4ToV5) {
              await db.execute(stmt);
            }
          }
          if (from < 6 && await has('channel_members')) {
            for (final stmt in migrateV5ToV6) {
              await db.execute(stmt);
            }
          }
          if (from < 10 && await has('messages')) {
            for (final stmt in migrateV9ToV10) {
              await db.execute(stmt);
            }
          }
          if (from < 11 && await has('messages')) {
            for (final stmt in migrateV10ToV11) {
              await db.execute(stmt);
            }
          }
          if (from < 14 && await has('messages')) {
            for (final stmt in migrateV13ToV14) {
              await db.execute(stmt);
            }
          }
          if (from < 15 && await has('channels')) {
            for (final stmt in migrateV14ToV15) {
              await db.execute(stmt);
            }
          }
          for (final stmt in ddl) {
            await db.execute(stmt);
          }
          if (from < 9) {
            for (final stmt in seedLabels) {
              await db.execute(stmt);
            }
          }
        },
      ),
    );
    // ponytail: trim 4 made every DM id derived from the pair, so a
    // local `one_to_one` row whose id is not `d`-prefixed is a
    // pre-trim channel the server has no record of — nothing can be
    // sent to it and nothing can arrive on it. Pre-release, so the
    // simplest correct answer is to drop it here (messages and
    // membership cascade) instead of carrying a migration; opening the
    // DM again derives the real id. Delete this line once no install
    // can hold a pre-trim row.
    await db.delete(
      'channels',
      where: "kind = 'one_to_one' AND channel_id NOT LIKE 'd%'",
    );
    return ChatStore._(db, selfUserId);
  }

  Future<void> close() async {
    await _changes.close();
    await db.close();
  }

  /// §5.3 — optimistic send. Inserts the message row in `pending`,
  /// enqueues the outbound op, bumps the channel's activity marker.
  /// All three writes in one transaction.
  Future<void> enqueueLocalMessage({
    required MessageRow message,
    required OutboundOpRow op,
    required int nowMs,
  }) async {
    await db.transaction((txn) async {
      await txn.insert('messages', _messageToRow(message));
      await txn.insert('outbound_ops', _outboundOpToRow(op));
      await txn.update(
        'channels',
        {
          'last_activity_ms': nowMs,
          'last_message_id': message.messageId,
          // Writing into a chat the user deleted brings it back.
          'deleted_locally': 0,
        },
        where: 'channel_id = ?',
        whereArgs: [message.channelId],
      );
    });
    _notify(const {'messages', 'outbound_ops', 'channels'});
  }

  /// Enqueue a standalone outbound op (no associated message row).
  /// Used for channel creation and other REST-only ops.
  Future<void> enqueueOutboundOp(OutboundOpRow op) async {
    await db.insert('outbound_ops', _outboundOpToRow(op));
    _notify(const {'outbound_ops'});
  }

  /// Flow A — dispatcher flip. Op row → `in_flight`, message → `sending`.
  Future<void> markOpInFlight({
    required String opId,
    required String? messageId,
    required int nowMs,
  }) async {
    await db.transaction((txn) async {
      await txn.rawUpdate(
        'UPDATE outbound_ops '
        "SET status = 'in_flight', dispatched_at = ?, attempts = attempts + 1 "
        'WHERE op_id = ?',
        [nowMs, opId],
      );
      if (messageId != null) {
        // Only a not-yet-sent message moves to `sending`. An edit, delete
        // or reaction also targets a message, one that is already sent,
        // delivered or read (or someone else's): flipping it back put a
        // clock on an edited message and nothing ever lifted it.
        await txn.update(
          'messages',
          {
            'message_state': MessageState.sending.wire,
            'state_updated_at': nowMs,
          },
          where: 'message_id = ? AND message_state = ?',
          whereArgs: [messageId, MessageState.pending.wire],
        );
      }
    });
    _notify(const {'outbound_ops', 'messages'});
  }

  /// Flow B — ACK success. Op row deleted, message promoted to `sent`
  /// with the server timestamp that places it in the channel (§6).
  Future<void> applyAckSuccess({
    required String opId,
    required String messageId,
    required int serverTimestampMs,
    required int nowMs,
  }) async {
    await db.transaction((txn) async {
      await txn.delete('outbound_ops', where: 'op_id = ?', whereArgs: [opId]);
      // Update server-stamped fields unconditionally, but ONLY raise
      // message_state to `sent` if the row hasn't already advanced
      // past it (e.g. a `MessageStateChanged{DELIVERED}` arriving
      // before this ACK). The states form a monotonic lifecycle —
      // SPIKE_A_SCHEMA.md §5.1 — and downgrading would flip a double
      // tick back to single.
      await txn.rawUpdate(
        '''
        UPDATE messages
           SET message_state = CASE
                 WHEN message_state IN (?, ?, ?) THEN ?
                 ELSE message_state
               END,
               state_updated_at = ?,
               server_timestamp_ms = ?
         WHERE message_id = ?
        ''',
        [
          MessageState.pending.wire,
          MessageState.sending.wire,
          MessageState.sent.wire,
          MessageState.sent.wire,
          nowMs,
          serverTimestampMs,
          messageId,
        ],
      );
      await txn.rawUpdate(_refreshLastMessageSql, [messageId]);
    });
    _notify(const {'outbound_ops', 'messages', 'channels'});
  }

  /// Apply a server-pushed `MessageStateChanged` event. Monotonic — the
  /// new state must be strictly LATER in the [MessageState] lifecycle
  /// (`pending < sending < sent < delivered < read < rejected`) than
  /// what's currently stored, otherwise the event is dropped (stale /
  /// reorder). No-op if the message row doesn't exist locally yet.
  Future<bool> applyMessageStateChange({
    required String messageId,
    required MessageState newState,
    required int changedAtMs,
  }) async {
    final rows = await db.query(
      'messages',
      columns: const ['message_state'],
      where: 'message_id = ?',
      whereArgs: [messageId],
      limit: 1,
    );
    if (rows.isEmpty) return false;
    final current = MessageState.fromWire(rows.single['message_state'] as String);
    if (newState.index <= current.index) return false;
    await db.update(
      'messages',
      {
        'message_state': newState.wire,
        'state_updated_at': changedAtMs,
      },
      where: 'message_id = ?',
      whereArgs: [messageId],
    );
    _notify(const {'messages'});
    return true;
  }

  /// Convenience read for the smoke test and any single-row fetch.
  Future<MessageRow?> fetchMessage(String messageId) async {
    final rows = await db.query(
      'messages',
      where: 'message_id = ?',
      whereArgs: [messageId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return _rowToMessage(rows.single);
  }

  Future<OutboundOpRow?> fetchOutboundOp(String opId) async {
    final rows = await db.query(
      'outbound_ops',
      where: 'op_id = ?',
      whereArgs: [opId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return _rowToOutboundOp(rows.single);
  }

  /// Transient reject or timeout → retry later with backoff.
  /// SPIKE_B_SYNC.md §5 Flow B / §6.
  Future<void> markOpRetrying({
    required String opId,
    required int nextRetryAt,
    required String reason,
  }) async {
    await db.update(
      'outbound_ops',
      {
        'status': OpStatus.retrying.wire,
        'next_retry_at': nextRetryAt,
        'last_error': reason,
        'dispatched_at': null,
      },
      where: 'op_id = ?',
      whereArgs: [opId],
    );
    _notify(const {'outbound_ops'});
  }

  /// Soft/hard retry limit exceeded → dead_letter. SPIKE_B_SYNC.md §6.
  /// Row stays until user acknowledges it from the UI (§10).
  Future<void> markOpDeadLetter({
    required String opId,
    required String reason,
    required String? messageId,
    required int nowMs,
  }) async {
    await db.transaction((txn) async {
      await txn.update(
        'outbound_ops',
        {
          'status': OpStatus.deadLetter.wire,
          'last_error': reason,
          'dispatched_at': null,
        },
        where: 'op_id = ?',
        whereArgs: [opId],
      );
      await _rollbackForTerminalOp(txn, opId, messageId, nowMs);
    });
    _notify(
      messageId != null
          ? const {'outbound_ops', 'messages'}
          // A channel-scoped op rolls back channel_members (a role
          // change) or drops the channel outright (a rejected create).
          : const {
              'outbound_ops',
              'channel_members',
              'channels',
              'messages',
              'invites',
            },
    );
  }

  /// Projection rollback for an op that has reached a terminal state —
  /// SPIKE_B_SYNC.md §8 + V3_ARCHITECTURE decision 11. What "roll back"
  /// means depends on what the op was:
  ///
  ///   * a create ([OpKind.chatPayload]) flips its optimistic row to
  ///     `rejected` so the bubble can offer Retry;
  ///   * an edit restores the body snapshotted at enqueue time, and
  ///     drops the "edited" label unless an *earlier* edit had already
  ///     landed (`last_edit_ms` is stamped only on ACK);
  ///   * a delete lifts its tombstone — the message comes back;
  ///   * a reaction is non-destructive (decision 11 excludes it), so
  ///     the local row stays and the UI just reports the failure;
  ///   * a role change ([OpKind.setMemberRole], decision 80) puts the
  ///     member back on the role it must have held.
  Future<void> _rollbackForTerminalOp(
    DatabaseExecutor txn,
    String opId,
    String? messageId,
    int nowMs,
  ) async {
    final opRows = await txn.query(
      'outbound_ops',
      columns: const [
        'kind',
        'rest_path',
        'payload',
        'resource_id',
        'target_channel_id',
      ],
      where: 'op_id = ?',
      whereArgs: [opId],
      limit: 1,
    );
    // The pre-kind default preserves old behaviour when the row is gone.
    final kind =
        opRows.isEmpty ? OpKind.chatPayload : opRows.single['kind'] as String;
    if (kind == OpKind.setMemberRole) {
      await _rollbackMemberRole(txn, opRows.single);
      return;
    }
    if (kind == OpKind.createChannel) {
      // The channel existed nowhere but here. A create the server has
      // permanently refused (an unknown peer, the §7.6 username-key
      // gate, a roster the server won't accept) used to leave its
      // optimistic row behind as a chat nobody can ever send to and
      // nothing can ever retry. Drop it, cascading members, messages,
      // reactions and the dedup set. The op row survives — nothing is
      // FK-bound to the channel — so the failure still reaches the user
      // carrying the server's own reason.
      final channelId = opRows.single['resource_id'] as String?;
      if (channelId != null) {
        await txn.delete(
          'channels',
          where: 'channel_id = ?',
          whereArgs: [channelId],
        );
        await txn.delete('invites',
            where: 'channel_id = ?', whereArgs: [channelId]);
      }
      return;
    }
    if (kind == OpKind.addMembers ||
        kind == OpKind.removeMember ||
        kind == OpKind.editChannel) {
      await _rollbackGroupOp(txn, opId, kind, opRows.single, nowMs);
      return;
    }
    if (messageId == null) return;
    switch (kind) {
      case OpKind.messageEdit:
        // The versions this edit (and any queued after it) kept go back
        // with it; what is left says whether the restored body is itself
        // an edit, and when it was written.
        final mark = await txn.query('message_versions',
            columns: const ['rowid', 'made_at_ms'],
            where: 'op_id = ?',
            whereArgs: [opId],
            limit: 1);
        if (mark.isEmpty) {
          // Queued before v8 kept versions.
          await txn.rawUpdate(
            'UPDATE messages '
            '   SET body = COALESCE(rollback_body, body), '
            '       rollback_body = NULL, '
            '       is_edited = CASE WHEN last_edit_ms IS NULL THEN 0 ELSE 1 END, '
            '       state_updated_at = ? '
            ' WHERE message_id = ?',
            [nowMs, messageId],
          );
          break;
        }
        await txn.delete('message_versions',
            where: 'message_id = ? AND rowid >= ?',
            whereArgs: [messageId, mark.single['rowid']]);
        final edited = (await txn.query('message_versions',
                where: 'message_id = ?', whereArgs: [messageId], limit: 1))
            .isNotEmpty;
        await txn.rawUpdate(
          'UPDATE messages '
          '   SET body = COALESCE(rollback_body, body), '
          '       rollback_body = NULL, is_edited = ?, last_edit_ms = ?, '
          '       state_updated_at = ? '
          ' WHERE message_id = ?',
          [
            edited ? 1 : 0,
            edited ? mark.single['made_at_ms'] : null,
            nowMs,
            messageId,
          ],
        );
      case OpKind.messageDelete:
        await txn.rawUpdate(
          'UPDATE messages '
          "   SET tombstoned = 0, tombstone_pending_until = NULL, "
          '       state_updated_at = ? '
          ' WHERE message_id = ?',
          [nowMs, messageId],
        );
      case OpKind.messageReaction:
        break;
      default:
        await txn.update(
          'messages',
          {
            'message_state': MessageState.rejected.wire,
            'state_updated_at': nowMs,
          },
          where: 'message_id = ?',
          whereArgs: [messageId],
        );
    }
  }

  /// Compensating write for a rejected add, remove or rename: the
  /// membership goes back and the actor's "added"/"removed"/"renamed"
  /// line (keyed `ge-<op_id>`) comes out.
  ///
  /// ponytail: a rejected rename keeps the new name locally — the old
  /// one isn't snapshotted. The UI only offers rename to owner and
  /// admins, which is who the server allows; snapshot it if that ever
  /// drifts.
  Future<void> _rollbackGroupOp(
    DatabaseExecutor txn,
    String opId,
    String kind,
    Map<String, Object?> op,
    int nowMs,
  ) async {
    final channelId = op['target_channel_id'] as String?;
    if (channelId == null) return;
    if (kind == OpKind.addMembers) {
      final bytes = op['payload'];
      final members = bytes is List<int> && bytes.isNotEmpty
          ? ((jsonDecode(utf8.decode(bytes)) as Map)['members'] as List?)
                  ?.cast<String>() ??
              const <String>[]
          : const <String>[];
      for (final userId in members) {
        await txn.update(
          'channel_members',
          {'removed_at': nowMs},
          where: 'channel_id = ? AND user_id = ?',
          whereArgs: [channelId, userId],
        );
        // decision 221: an add is an invite
        await txn.delete('invites',
            where: 'channel_id = ? AND to_user = ?',
            whereArgs: [channelId, userId]);
      }
    } else if (kind == OpKind.removeMember) {
      final userId = (op['rest_path'] as String? ?? '').split('/').last;
      await txn.update(
        'channel_members',
        {'removed_at': null},
        where: 'channel_id = ? AND user_id = ?',
        whereArgs: [channelId, userId],
      );
    }
    final gone = await txn.delete(
      'messages',
      where: 'message_id = ?',
      whereArgs: ['ge-$opId'],
    );
    if (gone == 0) return;
    await txn.rawUpdate(
      'UPDATE channels SET last_message_id = '
      '(SELECT message_id FROM messages '
      '  WHERE channel_id = channels.channel_id '
      '  ORDER BY $_newestFirst LIMIT 1) '
      'WHERE channel_id = ?',
      [channelId],
    );
  }

  /// Compensating write for a rejected `PATCH channels/{id}/members/
  /// {user_id}`: put the member back where they were.
  ///
  /// ponytail: the previous role is inferred, not snapshotted — the
  /// only assignable roles are `admin` and `member` (decision 80 makes
  /// the owner a forbidden target), so a rejected promote rolls back to
  /// `member` and a rejected demote to `admin`. Snapshot the old role
  /// on the op row if a third assignable role ever appears.
  Future<void> _rollbackMemberRole(
    DatabaseExecutor txn,
    Map<String, Object?> op,
  ) async {
    final channelId = op['target_channel_id'] as String?;
    final path = op['rest_path'] as String?;
    if (channelId == null || path == null) return;
    final userId = path.split('/').last;
    final bytes = op['payload'];
    if (bytes is! List<int> || bytes.isEmpty) return;
    final String requested;
    try {
      requested =
          (jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>)['role']
              as String;
    } catch (_) {
      return;
    }
    await txn.update(
      'channel_members',
      {'role': requested == 'admin' ? 'member' : 'admin'},
      where: 'channel_id = ? AND user_id = ?',
      whereArgs: [channelId, userId],
    );
  }

  /// Permanent reject. Roll back the projection and mark the op
  /// rejected. SPIKE_B_SYNC.md §5 Flow B / §8.
  ///
  /// Later ops on the same resource are left alone: with no server
  /// sequence (SYNC_PROTOCOL §6) a rejected op leaves no gap that would
  /// doom them, so each one stands or falls on its own.
  Future<void> applyPermanentReject({
    required String opId,
    required String reason,
    required String? messageId,
    required int nowMs,
  }) async {
    await db.transaction((txn) async {
      await txn.update(
        'outbound_ops',
        {
          'status': OpStatus.rejected.wire,
          'last_error': reason,
          'dispatched_at': null,
        },
        where: 'op_id = ?',
        whereArgs: [opId],
      );

      await _rollbackForTerminalOp(txn, opId, messageId, nowMs);
    });
    _notify(const {
      'outbound_ops',
      'messages',
      'channel_members',
      'channels',
      'invites',
    });
  }

  /// User tapped "dismiss" on a failure toast. Marks the terminal op
  /// acknowledged; GC removes it after 24h per SPIKE_B §11.
  Future<void> acknowledgeFailure({
    required String opId,
    required int nowMs,
  }) async {
    await db.update(
      'outbound_ops',
      {'acknowledged_at': nowMs},
      where: 'op_id = ?',
      whereArgs: [opId],
    );
    _notify(const {'outbound_ops'});
  }

  /// Manual retry: clone a terminal outbound_ops row into a brand-new
  /// pending op (new op_id, attempts=0, queued behind everything already
  /// on the resource — see [selectDispatchable]). The old
  /// terminal row is acknowledged so it stops showing in [fetchFailures].
  ///
  /// This is NOT a state transition on the failed row — terminal states
  /// (rejected / dead_letter / cascaded_rejection) don't un-terminate.
  /// Server dedup is by op_id, so the fresh id means the server treats
  /// it as a new intent even if the original actually reached it.
  ///
  /// For `chat_payload` ops, the linked message row is flipped back to
  /// `pending` and re-pointed at the new op.
  Future<void> manualRetry({
    required String failedOpId,
    required String newOpId,
    required int nowMs,
  }) async {
    await db.transaction((txn) async {
      final rows = await txn.query(
        'outbound_ops',
        where: 'op_id = ?',
        whereArgs: [failedOpId],
        limit: 1,
      );
      if (rows.isEmpty) {
        throw StateError('manualRetry: op $failedOpId not found');
      }
      final old = _rowToOutboundOp(rows.single);

      // A fresh insert, so it queues behind every op already on the
      // resource ([selectDispatchable] goes in insertion order).
      await txn.insert('outbound_ops', {
        'op_id': newOpId,
        'transport': old.transport.wire,
        'kind': old.kind,
        'rest_method': old.restMethod,
        'rest_path': old.restPath,
        'resource_id': old.resourceId,
        'payload': Uint8List.fromList(old.payload),
        'status': OpStatus.pending.wire,
        'attempts': 0,
        'next_retry_at': nowMs,
        'dispatched_at': null,
        'last_error': null,
        'acknowledged_at': null,
        'created_at': nowMs,
        'target_message_id': old.targetMessageId,
        'target_channel_id': old.targetChannelId,
      });

      // Dismiss the failed row so the UI stops showing it.
      await txn.update(
        'outbound_ops',
        {'acknowledged_at': nowMs},
        where: 'op_id = ?',
        whereArgs: [failedOpId],
      );

      // Only a create owns its message's lifecycle state. An edit /
      // delete / reaction retry re-sends an intent about a row that is
      // already `sent`; pulling it back to `pending` would put a clock
      // icon on somebody else's acked message.
      if (old.targetMessageId != null && old.kind == OpKind.chatPayload) {
        await txn.update(
          'messages',
          {
            'message_state': MessageState.pending.wire,
            'state_updated_at': nowMs,
          },
          where: 'message_id = ?',
          whereArgs: [old.targetMessageId],
        );
      }
    });
    _notify(const {'outbound_ops', 'messages'});
  }

  /// User-visible failures: rejected / dead_letter / cascaded_rejection
  /// with no acknowledged_at yet. SPIKE_B_SYNC.md §10.
  Future<List<OutboundOpRow>> fetchFailures() async {
    final rows = await db.rawQuery('''
      SELECT * FROM outbound_ops
      WHERE status IN ('rejected', 'dead_letter', 'cascaded_rejection')
        AND acknowledged_at IS NULL
      ORDER BY created_at DESC
    ''');
    return rows.map(_rowToOutboundOp).toList();
  }

  /// Flow C — in-flight rows whose ACK is overdue.
  /// SPIKE_B_SYNC.md §5 Flow C.
  Future<List<OutboundOpRow>> selectInFlightOlderThan({
    required int cutoffMs,
  }) async {
    final rows = await db.query(
      'outbound_ops',
      where: "status = 'in_flight' AND dispatched_at < ?",
      whereArgs: [cutoffMs],
    );
    return rows.map(_rowToOutboundOp).toList();
  }

  /// For the Flow A dispatcher query — returns up to one op per resource
  /// (the earliest unfinished), across all resources. See SPIKE_B §5 Flow A.
  ///
  /// "Earliest" is insertion order (`rowid`). One op per resource in
  /// flight keeps a sender's ops in the order they were made, which is
  /// all it is for now: the server no longer checks order (SYNC_PROTOCOL
  /// §6) and recipients cope with whatever order arrives.
  ///
  /// ponytail: the implicit rowid, not a column. A plain `VACUUM` may
  /// renumber it (in order, in practice) and the app never runs one on
  /// this database; add an explicit enqueue counter if that changes.
  Future<List<OutboundOpRow>> selectDispatchable({required int now}) async {
    final rows = await db.rawQuery(
      '''
      SELECT * FROM outbound_ops o1
      WHERE o1.status IN ('pending', 'retrying')
        AND o1.next_retry_at <= ?
        AND NOT EXISTS (
          SELECT 1 FROM outbound_ops o2
          WHERE o2.resource_id = o1.resource_id
            AND o2.rowid < o1.rowid
            AND o2.status IN ('pending', 'in_flight', 'retrying')
        )
      ORDER BY o1.resource_id, o1.rowid
      ''',
      [now],
    );
    return rows.map(_rowToOutboundOp).toList();
  }

  /// Anything still to send: queued, in flight or retrying. With [dueBy],
  /// only what can go out by then, not a retry backing off past it.
  Future<bool> hasUnsentOps({int? dueBy}) async {
    const unsent = "status IN ('pending', 'in_flight', 'retrying')";
    final rows = await db.query(
      'outbound_ops',
      columns: const ['op_id'],
      where: dueBy == null
          ? unsent
          : "$unsent AND (status = 'in_flight' OR next_retry_at <= ?)",
      whereArgs: [if (dueBy != null) dueBy],
      limit: 1,
    );
    return rows.isNotEmpty;
  }

  /// Do we hold a local row for [channelId]? Used on the derived-DM
  /// paths (trim 4), where "the channel exists" is a purely local
  /// question — the server keeps no row for a DM to ask.
  Future<bool> channelExists(String channelId) async => (await db.query(
        'channels',
        columns: const ['channel_id'],
        where: 'channel_id = ?',
        whereArgs: [channelId],
        limit: 1,
      ))
      .isNotEmpty;

  /// §3 — bootstrap a channel row. Used in scaffold tests. Production
  /// code will call higher-level repositories.
  Future<void> insertChannel({
    required String channelId,
    required String kind,
    required String ownerUserId,
    required int createdAt,
    String? name,
    String? avatarUrl,
  }) async {
    await db.insert('channels', {
      'channel_id': channelId,
      'kind': kind,
      'name': name,
      'avatar_url': avatarUrl,
      'owner_user_id': ownerUserId,
      'created_at': createdAt,
      'last_activity_ms': createdAt,
      'last_message_id': null,
      'unread_count': 0,
      'last_read_message_id': null,
      'tombstoned': 0,
    });
    _notify(const {'channels'});
  }

  // --- Inbound writers --------------------------------------------------
  //
  // Per SPIKE_A_SCHEMA.md §5.4: receiver-side application of WS_PUSH
  // fanout. Every mutating writer is paired with an `op_id_seen` INSERT
  // inside a single transaction — on gate failure the seen row is still
  // written so a re-fanout of the same op_id does not re-evaluate
  // (SYNC_PROTOCOL.md §7.2).
  //
  // Authorship and existence gates (§6a.4) are silent: a rejected payload
  // leaves no user-visible trace, only a flag on the returned future for
  // caller-side observability if wanted. Each method returns whether the
  // payload was applied (true) or dropped by the gate (false).

  /// Recipient-side dedup check (SYNC_PROTOCOL.md §7.2). Called before
  /// applying a push so the receiver can skip decode entirely on hits.
  ///
  /// A receipt for a group comes over 1:1 (decision 218), and there may be no
  /// chat with its sender to remember it by: it is remembered in the group
  /// then, so with no such chat the groups are looked through too.
  Future<bool> hasSeenOpId(String channelId, String opId) async =>
      (await db.rawQuery('''
        SELECT 1 FROM op_id_seen WHERE op_id = ?2 AND channel_id IN (
          SELECT ?1 UNION ALL
          SELECT channel_id FROM channels WHERE kind = 'group'
             AND NOT EXISTS (SELECT 1 FROM channels WHERE channel_id = ?1))
         LIMIT 1''', [channelId, opId])).isNotEmpty;

  /// SYNC_PROTOCOL §10.6 — the pull pointer: the newest
  /// server_timestamp_ms among the pushes this account has handled, i.e.
  /// the next pull's `since`. 0 until [initSyncPointer] or
  /// [setSyncPointer].
  /// Decision 305: [channelId]'s [localCut] (0 for none), and whether a
  /// message is stored at [atMs], and the newest message of [author]'s
  /// at or before it (null for none).
  Future<({int cut, bool held, int? newestOwn})> lossCheck(
      String channelId, String author, int atMs) async {
    final r = (await db.rawQuery('''
      SELECT (SELECT COALESCE(local_cut_ms, 0) FROM channels
               WHERE channel_id = ?1) AS cut,
             EXISTS (SELECT 1 FROM messages WHERE channel_id = ?1
                       AND server_timestamp_ms = ?3 AND $_notImported) AS held,
             (SELECT MAX(server_timestamp_ms) FROM messages
               WHERE channel_id = ?1 AND author_user_id = ?2
                 AND server_timestamp_ms <= ?3 AND $_notImported) AS newest_own
    ''', [channelId, author, atMs])).single;
    return (
      cut: (r['cut'] as int?) ?? 0,
      held: r['held'] == 1,
      newestOwn: r['newest_own'] as int?,
    );
  }

  /// Decision 305: [author]'s messages in [channelId] stamped after
  /// [afterMs] up to [upToMs], oldest first, at most [limit]: the copies
  /// this phone sends back to an author who lost them. Not a deleted,
  /// timed, undecrypted or imported one, nor a group event.
  Future<List<MessageRow>> fetchAuthoredBetween(
      String channelId, String author, int afterMs, int upToMs,
      {int limit = 50}) async {
    final rows = await db.query(
      'messages',
      where: 'channel_id = ? AND author_user_id = ? '
          'AND server_timestamp_ms > ? AND server_timestamp_ms <= ? '
          'AND tombstoned = 0 AND timer_sec IS NULL AND $_notImported '
          'AND content_type IS NOT ? AND content_type IS NOT ?',
      whereArgs: [
        channelId, author, afterMs, upToMs, kUndecryptedType, kGroupEventType
      ],
      orderBy: 'server_timestamp_ms',
      limit: limit,
    );
    return rows.map(_rowToMessage).toList();
  }

  Future<int> syncPointer() async {
    final rows =
        await db.query('sync_state', columns: const ['newest_handled_ms']);
    return rows.isEmpty ? 0 : rows.single['newest_handled_ms'] as int;
  }

  /// Where a fresh database's pointer starts; a no-op once it has one.
  Future<void> initSyncPointer(int ms) => db.rawInsert(
        'INSERT OR IGNORE INTO sync_state (id, newest_handled_ms) '
        'VALUES (1, ?)',
        [ms],
      );

  /// Move [syncPointer] to [ms]. Never backwards: the MAX makes a late,
  /// smaller write a no-op.
  Future<void> setSyncPointer(int ms) => db.rawInsert(
        'INSERT INTO sync_state (id, newest_handled_ms) VALUES (1, ?) '
        'ON CONFLICT(id) DO UPDATE SET '
        'newest_handled_ms = MAX(newest_handled_ms, excluded.newest_handled_ms)',
        [ms],
      );

  /// Recipient-side dedup record (SYNC_PROTOCOL.md §7.2), for the apply
  /// paths that write it on their own rather than inside one of the
  /// inbound writers' transactions below.
  ///
  /// `op_id_seen.channel_id` is `REFERENCES channels(channel_id) ON
  /// DELETE CASCADE`, so a row for a channel we hold no local copy of
  /// is both a FOREIGN KEY error and pointless — had the channel ever
  /// existed the row would have cascaded away with it. The `WHERE
  /// EXISTS` makes that a no-op instead of a constraint failure, in one
  /// statement so nothing can delete the channel between the check and
  /// the insert. `OR IGNORE` because a re-fanout can race the
  /// [hasSeenOpId] probe.
  Future<void> markOpIdSeen(
    String channelId,
    String opId,
    int nowMs,
  ) =>
      db.rawInsert(_markOpIdSeenSql, [channelId, opId, nowMs, channelId]);

  /// §5.4 — TYPE_MESSAGE_CREATE / TYPE_MESSAGE_FORWARD apply.
  ///
  /// Inserts the message row, advances the channel's activity marker,
  /// bumps `unread_count` iff the sender is not the local user, applies
  /// any edit / delete / reaction that arrived before it (§6b), and
  /// records `op_id_seen`. All in one transaction, so a message whose
  /// delete came first is never visible un-deleted.
  ///
  /// A `message_id` we already hold is a duplicate delivery, and a
  /// duplicate delivery is a complete no-op: no second row, and no
  /// movement of the chat-list preview or the unread count either.
  /// The §7.2 `op_id_seen` gate upstream cannot catch these, because
  /// the same message can legitimately reach us twice under two
  /// different `op_id`s (a queue drained twice, a re-send). This was a
  /// plain INSERT, so the second copy raised a UNIQUE constraint
  /// failure that rolled the whole transaction back — including the
  /// `op_id_seen` row, so the dedup set never even learned about the
  /// op, and the receiver's error path swallowed the exception.
  Future<void> applyInboundMessage({
    required String localUserId,
    required String channelId,
    required String opId,
    required String messageId,
    required String senderUserId,
    required String? body,
    required String? contentType,
    required Uint8List? attachments,
    required Uint8List? forwardSource,
    required String? replyToMessageId,
    required int clientTimestampMs,
    required int serverTimestampMs,
    required int nowMs,
    int? timerSec,
    Uint8List? secure,
    Uint8List? linkPreview,
  }) async {
    // Decision 222: a timed message whose time is up before it got here
    // never shows its content, only its place, like one that expired here
    // ([deleteExpiredMessages]); it never counts as unread.
    final expired =
        timerSec != null && serverTimestampMs + timerSec * 1000 <= nowMs;
    final bumpUnread = senderUserId != localUserId && !expired;
    var inserted = false;
    await db.transaction((txn) async {
      inserted = await txn.insert(
            'messages',
            {
              'message_id': messageId,
              'channel_id': channelId,
              'author_user_id': senderUserId,
              'body': expired ? null : body,
              'content_type': expired ? kExpiredType : contentType,
              'reply_to_message_id': replyToMessageId,
              'attachments': expired ? null : attachments,
              'forward_source': expired ? null : forwardSource,
              'client_timestamp_ms': clientTimestampMs,
              'server_timestamp_ms': serverTimestampMs,
              'message_state': MessageState.sent.wire,
              'state_updated_at': nowMs,
              'is_edited': 0,
              'last_edit_ms': null,
              'tombstoned': expired ? 1 : 0,
              'tombstone_pending_until': null,
              'timer_sec': timerSec,
              'secure': expired ? null : secure,
              'link_preview': expired ? null : linkPreview,
            },
            conflictAlgorithm: ConflictAlgorithm.ignore,
          ) !=
          0;
      if (inserted) {
        // MAX: a late arrival of an older message must not push the
        // chat down the list.
        await txn.rawUpdate(
          bumpUnread
              ? 'UPDATE channels '
                  'SET last_activity_ms = MAX(last_activity_ms, ?), '
                  '    unread_count = unread_count + 1, deleted_locally = 0 '
                  'WHERE channel_id = ?'
              : 'UPDATE channels '
                  'SET last_activity_ms = MAX(last_activity_ms, ?), '
                  '    deleted_locally = 0 '
                  'WHERE channel_id = ?',
          [serverTimestampMs, channelId],
        );
        await txn.rawUpdate(_refreshLastMessageSql, [messageId]);
        // §6b — ops on this message that got here first, in server
        // order, through the same gates as if they had come after it.
        final early = await txn.query(
          'pending_ops',
          where: 'target_message_id = ?',
          whereArgs: [messageId],
          orderBy: 'server_timestamp_ms, op_id',
        );
        for (final op in early) {
          await _applyOrPark(txn, op, nowMs);
        }
        if (early.isNotEmpty) {
          await txn.delete(
            'pending_ops',
            where: 'target_message_id = ?',
            whereArgs: [messageId],
          );
        }
      }
      await txn.rawInsert(
        _markOpIdSeenSql,
        [channelId, opId, nowMs, channelId],
      );
    });
    _notify(inserted
        ? const {'messages', 'reactions', 'channels', 'op_id_seen'}
        : const {'op_id_seen'});
  }

  /// A [GroupEvent] line, from the §10.2 event a recipient got or the
  /// action the actor just took. Ordered at [atMs] like any message, and
  /// brings a deleted chat back like one, but never counts as unread.
  /// Idempotent on [messageId].
  Future<void> insertGroupEvent({
    required String channelId,
    required String messageId,
    required String actorUserId,
    required GroupEvent event,
    required int atMs,
  }) async {
    var inserted = false;
    await db.transaction((txn) async {
      inserted = await txn.insert(
            'messages',
            {
              'message_id': messageId,
              'channel_id': channelId,
              'author_user_id': actorUserId,
              'body': event.encode(),
              'content_type': kGroupEventType,
              'client_timestamp_ms': atMs,
              'server_timestamp_ms': atMs,
              'message_state': MessageState.sent.wire,
              'state_updated_at': atMs,
            },
            conflictAlgorithm: ConflictAlgorithm.ignore,
          ) !=
          0;
      if (!inserted) return;
      await txn.rawUpdate(
        'UPDATE channels '
        'SET last_activity_ms = MAX(last_activity_ms, ?), deleted_locally = 0 '
        'WHERE channel_id = ?',
        [atMs, channelId],
      );
      await txn.rawUpdate(_refreshLastMessageSql, [messageId]);
    });
    if (inserted) _notify(const {'messages', 'channels'});
  }

  /// Decision 342: another app's chat export into [channelId]. Never
  /// unread, never sent. [rows] carry ids made from what they say, so
  /// importing the same chat again adds only what is new, and an export
  /// with the media fills in what one without it left out. Returns how many
  /// messages were added or filled in.
  ///
  /// In slices, not one transaction: 40,000 rows take a phone seconds, and
  /// a push wake's engine waits only so long for the lock (`busy_timeout`).
  /// Cut short, the next import of the chat adds the rest.
  Future<int> importMessages(String channelId, List<MessageRow> rows) async {
    if (rows.isEmpty) return 0;
    var changed = 0;
    for (var from = 0; from < rows.length; from += _importSlice) {
      await db.transaction((txn) async {
        Future<int> writes() async =>
            (await txn.rawQuery('SELECT total_changes() AS n')).single['n']
                as int;
        final before = await writes();
        final batch = txn.batch();
        for (final m in rows.skip(from).take(_importSlice)) {
          assert(m.imported && m.channelId == channelId);
          final row = _messageToRow(m);
          batch.rawInsert(
            'INSERT INTO messages (${row.keys.join(', ')}) '
            'VALUES (${List.filled(row.length, '?').join(', ')}) '
            'ON CONFLICT (message_id) DO UPDATE SET body = excluded.body, '
            '  content_type = excluded.content_type, '
            '  attachments = excluded.attachments '
            'WHERE messages.attachments IS NULL '
            '  AND excluded.attachments IS NOT NULL',
            row.values.toList(),
          );
        }
        await batch.commit(noResult: true);
        changed += await writes() - before;
      });
    }
    await db.transaction((txn) async {
      await txn.rawUpdate(
        'UPDATE channels SET deleted_locally = 0, last_activity_ms = '
        'MAX(last_activity_ms, ?) WHERE channel_id = ?',
        [rows.map((m) => m.displayTimestampMs).reduce(max), channelId],
      );
      await txn.rawUpdate(_refreshLastMessageSql, [rows.first.messageId]);
    });
    _notify(const {'messages', 'channels'});
    return changed;
  }

  static const _importSlice = 2000;

  /// The imported messages in [channelId] that have their file, so a
  /// second import of the chat copies only the files still missing.
  Future<Set<String>> importedWithMedia(String channelId) async => {
        for (final r in await db.query('messages',
            columns: const ['message_id'],
            where: 'channel_id = ? AND message_state = ? '
                'AND attachments IS NOT NULL',
            whereArgs: [channelId, MessageState.imported.wire]))
          r['message_id'] as String,
      };

  /// §5.4 — TYPE_MESSAGE_UPDATE apply with §6a.4 authorship gate.
  ///
  /// Gate: the row must be authored by [senderUserId] and not be
  /// tombstoned. Gate miss → silent drop; `op_id_seen` still written so
  /// re-fanout is a no-op. A row we don't hold yet parks the edit
  /// (SYNC_PROTOCOL §6b). Returns `true` iff the update applied now.
  Future<bool> applyInboundMessageUpdate({
    required String channelId,
    required String opId,
    required String messageId,
    required String senderUserId,
    required String? body,
    required String? contentType,
    required Uint8List? attachments,
    required int serverTimestampMs,
    required int nowMs,
  }) =>
      _applyInboundTargeted({
        'op_id': opId,
        'channel_id': channelId,
        'target_message_id': messageId,
        'kind': 'update',
        'sender_user_id': senderUserId,
        'server_timestamp_ms': serverTimestampMs,
        'body': body,
        'content_type': contentType,
        'attachments': attachments,
      }, nowMs);

  /// §5.4 — TYPE_MESSAGE_DELETE apply with §6a.4 authorship gate.
  ///
  /// Gate: the row is authored by [senderUserId], and the delete was
  /// made within [kDeleteForEveryoneWindow] (plus [kDeleteForEveryoneGrace])
  /// of the message's server time (decision 222, SYNC_PROTOCOL §20.1).
  /// [madeAtMs] is when the sender made the delete: its op id's UUIDv7
  /// time, or the op a re-send stands for; null reads it from [opId].
  /// Gate miss → silent drop; `op_id_seen` still written. A row we don't
  /// hold yet parks the delete, so the message lands already tombstoned
  /// (§6b). Returns `true` iff the tombstone applied now.
  Future<bool> applyInboundMessageDelete({
    required String channelId,
    required String opId,
    required String messageId,
    required String senderUserId,
    required int serverTimestampMs,
    required int nowMs,
    int? madeAtMs,
  }) =>
      _applyInboundTargeted({
        'op_id': opId,
        'channel_id': channelId,
        'target_message_id': messageId,
        'kind': 'delete',
        'sender_user_id': senderUserId,
        'server_timestamp_ms': serverTimestampMs,
        if (madeAtMs != null) 'made_at_ms': madeAtMs,
      }, nowMs);

  /// §5.4 — TYPE_REACTION_ADD apply. Target must not be tombstoned;
  /// duplicate (message_id, user_id, emoji) is a no-op via INSERT OR
  /// IGNORE. A target we don't hold yet parks it (§6b).
  Future<bool> applyInboundReactionAdd({
    required String channelId,
    required String opId,
    required String messageId,
    required String senderUserId,
    required String emoji,
    required int serverTimestampMs,
    required int nowMs,
  }) =>
      _applyInboundTargeted({
        'op_id': opId,
        'channel_id': channelId,
        'target_message_id': messageId,
        'kind': 'reaction_add',
        'sender_user_id': senderUserId,
        'server_timestamp_ms': serverTimestampMs,
        'emoji': emoji,
      }, nowMs);

  /// §5.4 — TYPE_REACTION_REMOVE apply. Tombstone state is irrelevant —
  /// removing a reaction on a deleted message is a legitimate no-op. A
  /// target we don't hold yet parks it (§6b).
  Future<bool> applyInboundReactionRemove({
    required String channelId,
    required String opId,
    required String messageId,
    required String senderUserId,
    required String emoji,
    required int serverTimestampMs,
    required int nowMs,
  }) =>
      _applyInboundTargeted({
        'op_id': opId,
        'channel_id': channelId,
        'target_message_id': messageId,
        'kind': 'reaction_remove',
        'sender_user_id': senderUserId,
        'server_timestamp_ms': serverTimestampMs,
        'emoji': emoji,
      }, nowMs);

  /// Decision 134 — TYPE_EVENT_RSVP apply (SYNC_PROTOCOL §25.3): the
  /// sender's answer to an event, kept unless a newer one is. A target we
  /// don't hold yet parks it (§6b).
  Future<bool> applyInboundRsvp({
    required String channelId,
    required String opId,
    required String messageId,
    required String senderUserId,
    required bool going,
    required int serverTimestampMs,
    required int nowMs,
  }) =>
      _applyInboundTargeted({
        'op_id': opId,
        'channel_id': channelId,
        'target_message_id': messageId,
        'kind': 'rsvp',
        'sender_user_id': senderUserId,
        'server_timestamp_ms': serverTimestampMs,
        'emoji': going ? 'going' : 'not_going',
      }, nowMs);

  /// Our own answer to an event and its outbound op, in one transaction.
  Future<void> enqueueRsvp({
    required String messageId,
    required String userId,
    required bool going,
    required OutboundOpRow op,
    required int nowMs,
  }) async {
    await db.transaction((txn) async {
      await txn.rawInsert(_rsvpSql, [messageId, userId, going ? 1 : 0, nowMs]);
      await txn.insert('outbound_ops', _outboundOpToRow(op));
    });
    _notify(const {'event_rsvps', 'outbound_ops'});
  }

  /// One inbound op that targets a message, as a `pending_ops`-shaped
  /// row: apply it (or park it) and record `op_id_seen`, in one
  /// transaction.
  Future<bool> _applyInboundTargeted(
    Map<String, Object?> op,
    int nowMs,
  ) async {
    var applied = false;
    final channelId = op['channel_id'];
    await db.transaction((txn) async {
      applied = await _applyOrPark(txn, op, nowMs);
      await txn.rawInsert(
        _markOpIdSeenSql,
        [channelId, op['op_id'], nowMs, channelId],
      );
    });
    _notify(applied
        ? const {'messages', 'reactions', 'op_id_seen'}
        : const {'op_id_seen'});
    return applied;
  }

  /// The §6a.4 gates for an op on an existing message, or — when the
  /// message isn't here yet — park the op in `pending_ops` for
  /// [applyInboundMessage] to replay (SYNC_PROTOCOL §6b). Authorship is
  /// checked against the message once it is known, never at park time.
  Future<bool> _applyOrPark(
    DatabaseExecutor txn,
    Map<String, Object?> op,
    int nowMs,
  ) async {
    final messageId = op['target_message_id'] as String;
    final sender = op['sender_user_id'] as String;
    final rows = await txn.query(
      'messages',
      columns: const [
        'author_user_id',
        'tombstoned',
        'server_timestamp_ms',
        'last_edit_ms',
        'timer_sec',
        'content_type',
      ],
      where: 'message_id = ?',
      whereArgs: [messageId],
      limit: 1,
    );
    if (rows.isEmpty) {
      // ponytail: a parked delete is judged by its own op id's time; a
      // re-send (decision 188) that also beat its message loses the
      // original's. Add a pending_ops column if that pair ever matters.
      await _park(txn, {...op}..remove('made_at_ms'), nowMs);
      return false;
    }
    final byAuthor = rows.single['author_user_id'] == sender;
    final live = rows.single['tombstoned'] == 0;
    // Decision 222: a timed message whose time is up takes nothing more,
    // even before the sweep has removed it.
    final timer = rows.single['timer_sec'] as int?;
    final sentAt = rows.single['server_timestamp_ms'] as int?;
    if (timer != null && sentAt != null && sentAt + timer * 1000 <= nowMs) {
      return false;
    }
    switch (op['kind']) {
      case 'update':
        if (!live || !byAuthor) return false;
        final at = op['server_timestamp_ms'] as int;
        final lastEdit = rows.single['last_edit_ms'] as int?;
        if (lastEdit != null && at < lastEdit) {
          // An older edit landing after a newer one: history only.
          await txn.insert('message_versions',
              {'message_id': messageId, 'body': op['body'], 'made_at_ms': at});
          return true;
        }
        await txn.rawInsert(_keepVersionSql, [null, messageId]);
        await txn.update(
          'messages',
          {
            'body': op['body'],
            'content_type': op['content_type'],
            'attachments': op['attachments'],
            'is_edited': 1,
            'last_edit_ms': op['server_timestamp_ms'],
            'state_updated_at': nowMs,
          },
          where: 'message_id = ?',
          whereArgs: [messageId],
        );
      case 'delete':
        if (!byAuthor) return false;
        final made =
            op['made_at_ms'] as int? ?? uuid7Ms(op['op_id'] as String);
        final sent = rows.single['server_timestamp_ms'] as int?;
        if (made != null &&
            sent != null &&
            made - sent >
                (kDeleteForEveryoneWindow + kDeleteForEveryoneGrace)
                    .inMilliseconds) {
          return false;
        }
        await txn.update(
          'messages',
          {
            'tombstoned': 1,
            'body': null,
            'content_type': null,
            'attachments': null,
            'secure': null,
            'link_preview': null,
            'state_updated_at': nowMs,
          },
          where: 'message_id = ?',
          whereArgs: [messageId],
        );
        await txn.delete('message_versions',
            where: 'message_id = ?', whereArgs: [messageId]);
      case 'reaction_add':
        if (!live) return false;
        await txn.rawInsert(
          'INSERT OR IGNORE INTO reactions '
          '(message_id, user_id, emoji, added_at) VALUES (?, ?, ?, ?)',
          [messageId, sender, op['emoji'], nowMs],
        );
      case 'reaction_remove':
        await txn.delete(
          'reactions',
          where: 'message_id = ? AND user_id = ? AND emoji = ?',
          whereArgs: [messageId, sender, op['emoji']],
        );
      case 'rsvp':
        // An event's (decision 133's text/calendar), still there.
        if (!live || rows.single['content_type'] != 'text/calendar') {
          return false;
        }
        await txn.rawInsert(_rsvpSql, [
          messageId,
          sender,
          op['emoji'] == 'going' ? 1 : 0,
          op['server_timestamp_ms'],
        ]);
      default:
        return false;
    }
    return true;
  }

  /// Keep [op] until its target message arrives.
  ///
  /// ponytail: bounded at 30 days and 1,000 rows, pruned on every park.
  /// Past that an early op is lost — usually an edit or reaction on a
  /// message this device never receives at all (sent before we joined,
  /// or cleared with "Delete chat"). Raise the bounds if real
  /// out-of-order windows ever come near them.
  Future<void> _park(
    DatabaseExecutor txn,
    Map<String, Object?> op,
    int nowMs,
  ) async {
    // Nothing to wait for in a channel we don't hold (and the FK would
    // refuse the row).
    final channel = await txn.query(
      'channels',
      columns: const ['channel_id'],
      where: 'channel_id = ?',
      whereArgs: [op['channel_id']],
      limit: 1,
    );
    if (channel.isEmpty) return;
    await txn.insert(
      'pending_ops',
      {...op, 'received_at': nowMs},
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
    await txn.delete(
      'pending_ops',
      where: 'received_at < ?',
      whereArgs: [nowMs - const Duration(days: 30).inMilliseconds],
    );
    await txn.rawDelete(
      'DELETE FROM pending_ops WHERE op_id NOT IN '
      '(SELECT op_id FROM pending_ops ORDER BY received_at DESC LIMIT 1000)',
    );
  }

  // --- Contacts ----------------------------------------------------------

  /// Upsert a contact row (INSERT OR REPLACE).
  Future<void> upsertContact({
    required String userId,
    String? username,
    String? displayName,
    String? avatarUrl,
    String? statusText,
    String? phoneHash,
    String? contactBookName,
    required int nowMs,
  }) async {
    await db.insert(
      'contacts',
      {
        'user_id': userId,
        'username': username,
        'display_name': displayName,
        'avatar_url': avatarUrl,
        'status_text': statusText,
        'phone_hash': phoneHash,
        'contact_book_name': contactBookName,
        'last_refreshed_ms': nowMs,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    _notify(const {'contacts'});
  }

  /// Apply a server-fanned `ProfileEdited` to the local contact row.
  ///
  /// Each parameter is a `($PresentField, value)` tuple — `null` for
  /// the outer field means "the proto didn't carry this field; leave
  /// it alone." A present-but-empty string means "the user cleared it"
  /// per `ProfileEdited`'s proto-`optional` semantics, and we write
  /// NULL to the column. Existing fields not mentioned in the proto
  /// (phone_hash, contact_book_name, the locally-set username if this
  /// is a profile-only edit) are preserved.
  ///
  /// If no contact row exists for [userId], inserts one with just the
  /// supplied fields — the next `discoverContacts` call will fill in
  /// phone_hash and contact_book_name when the user's number lands in
  /// the address book.
  Future<void> applyProfileEdit({
    required String userId,
    ({String? value})? displayName,
    ({String? value})? avatarUrl,
    ({String? value})? statusText,
    required int nowMs,
  }) async {
    final updates = <String, Object?>{'last_refreshed_ms': nowMs};
    if (displayName != null) updates['display_name'] = displayName.value;
    if (avatarUrl != null) updates['avatar_url'] = avatarUrl.value;
    if (statusText != null) updates['status_text'] = statusText.value;

    final existing = await db.query(
      'contacts',
      columns: const ['user_id'],
      where: 'user_id = ?',
      whereArgs: [userId],
      limit: 1,
    );
    if (existing.isEmpty) {
      await db.insert('contacts', {
        'user_id': userId,
        ...updates,
      });
    } else {
      await db.update(
        'contacts',
        updates,
        where: 'user_id = ?',
        whereArgs: [userId],
      );
    }
    _notify(const {'contacts'});
  }

  /// Apply a server-fanned `UsernameChanged` — sets the contact row's
  /// `username` column. Empty string in [newUsername] is treated as
  /// "user cleared their handle" and writes NULL to the column.
  Future<void> applyUsernameChange({
    required String userId,
    required String newUsername,
    required int nowMs,
  }) async {
    final value = newUsername.isEmpty ? null : newUsername;
    final existing = await db.query(
      'contacts',
      columns: const ['user_id'],
      where: 'user_id = ?',
      whereArgs: [userId],
      limit: 1,
    );
    if (existing.isEmpty) {
      await db.insert('contacts', {
        'user_id': userId,
        'username': value,
        'last_refreshed_ms': nowMs,
      });
    } else {
      await db.update(
        'contacts',
        {'username': value, 'last_refreshed_ms': nowMs},
        where: 'user_id = ?',
        whereArgs: [userId],
      );
    }
    _notify(const {'contacts'});
  }

  /// Save contact (decision 153): the name you chose, in the slot the
  /// address book fills, so the §2.4 resolver puts it first everywhere.
  /// Discovery only rewrites rows whose phone matched, and the other
  /// writers carry the column forward. An empty [name] takes it back off.
  Future<void> setContactBookName(String userId, String name) async {
    await db.update(
      'contacts',
      {'contact_book_name': name.isEmpty ? null : name},
      where: 'user_id = ?',
      whereArgs: [userId],
    );
    _notify(const {'contacts'});
  }

  /// AUTH_CONTRACT §7.4: hashes a lookup found no account for since
  /// [sinceMs], still cooling down.
  Future<Set<String>> recentLookupMisses(int sinceMs) async {
    final rows = await db.query('phone_lookup_misses',
        columns: ['phone_hash'], where: 'checked_ms > ?', whereArgs: [sinceMs]);
    return {for (final r in rows) r['phone_hash'] as String};
  }

  /// Records [hashes] as checked at [nowMs] and not on Vartalap.
  Future<void> recordLookupMisses(Iterable<String> hashes, int nowMs) async {
    final batch = db.batch();
    for (final h in hashes) {
      batch.insert('phone_lookup_misses', {'phone_hash': h, 'checked_ms': nowMs},
          conflictAlgorithm: ConflictAlgorithm.replace);
    }
    await batch.commit(noResult: true);
  }

  /// Decision 285: someone in the address book can be found now, so no
  /// miss waits out its cooldown: the next lookup asks for every number.
  Future<void> clearLookupMisses() => db.delete('phone_lookup_misses');

  /// Address-book names for contacts already matched by phone hash
  /// (hash → name), so a renamed entry shows without a lookup.
  Future<void> setContactBookNamesByPhoneHash(Map<String, String> names) async {
    final batch = db.batch();
    names.forEach((hash, name) => batch.rawUpdate(
        'UPDATE contacts SET contact_book_name = ? '
        'WHERE phone_hash = ? AND contact_book_name IS NOT ?',
        [name, hash, name]));
    final changed = await batch.commit();
    if (changed.any((n) => n != 0)) _notify(const {'contacts'});
  }

  /// All contacts, sorted by display name.
  Future<List<ContactRow>> fetchContacts() async {
    final rows = await db.query(
      'contacts',
      orderBy: 'COALESCE(contact_book_name, display_name, username, user_id)',
    );
    return rows
        .map((r) => ContactRow(
              userId: r['user_id'] as String,
              username: r['username'] as String?,
              displayName: r['display_name'] as String?,
              avatarUrl: r['avatar_url'] as String?,
              statusText: r['status_text'] as String?,
              phoneHash: r['phone_hash'] as String?,
              contactBookName: r['contact_book_name'] as String?,
              lastRefreshedMs: r['last_refreshed_ms'] as int,
            ))
        .toList();
  }

  /// The other participant of a DM channel, as seen by [selfUserId].
  ///
  /// Trim 4: a DM id is `dm_chan(self, peer)` and the server checks
  /// that derivation against the `peer` every op carries, so the
  /// dispatcher has to name the peer on the way out. The hash cannot
  /// be inverted, so it is read back from the membership rows written
  /// when the DM was opened (or when its first message arrived).
  /// Null if the channel is unknown locally.
  Future<String?> dmPeer(String channelId, String selfUserId) async {
    final rows = await db.query(
      'channel_members',
      columns: const ['user_id'],
      where: 'channel_id = ? AND user_id != ? AND removed_at IS NULL',
      whereArgs: [channelId, selfUserId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return rows.single['user_id'] as String;
  }

  /// Insert a channel member row.
  Future<void> insertChannelMember({
    required String channelId,
    required String userId,
    required String role,
    required int joinedAt,
  }) async {
    await db.insert(
      'channel_members',
      {
        'channel_id': channelId,
        'user_id': userId,
        'role': role,
        'joined_at': joinedAt,
        'removed_at': null,
      },
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
    _notify(const {'channel_members'});
  }

  /// Upsert a membership row, role included — decision 80. Role changes
  /// and owner succession reach every client as a RE-announced
  /// `ChannelMemberAdded{members:[user], role}`, so the projection has
  /// to overwrite the role of a row it already has (plain
  /// [insertChannelMember] is INSERT OR IGNORE and would drop it).
  /// Also clears `removed_at`, so a re-add resurrects the row, joining
  /// at [joinedAt]: what was sent while the member was out never
  /// reached them, and its ticks don't wait for them (decision 202).
  ///
  /// An empty [role] means the announce carried none: a new row lands as
  /// `member` and an existing row keeps whatever role it holds.
  ///
  /// A `role = 'owner'` announce is the succession event: the channel's
  /// `owner_user_id` moves with it, and the outgoing owner (if still a
  /// member) falls back to `member`.
  Future<void> upsertChannelMember({
    required String channelId,
    required String userId,
    required String role,
    required int joinedAt,
  }) async {
    await db.transaction((txn) async {
      await txn.rawInsert(
        'INSERT INTO channel_members '
        '  (channel_id, user_id, role, joined_at, removed_at) '
        'VALUES (?, ?, ?, ?, NULL) '
        'ON CONFLICT(channel_id, user_id) DO UPDATE SET '
        "  role = CASE WHEN ? = '' THEN channel_members.role "
        '              ELSE excluded.role END, '
        '  joined_at = CASE WHEN channel_members.removed_at IS NULL '
        '              THEN channel_members.joined_at '
        '              ELSE excluded.joined_at END, '
        '  removed_at = NULL',
        [channelId, userId, role.isEmpty ? 'member' : role, joinedAt, role],
      );
      if (role != 'owner') return;
      await txn.rawUpdate(
        "UPDATE channel_members SET role = 'member' "
        ' WHERE channel_id = ? AND user_id != ? AND role = ?',
        [channelId, userId, 'owner'],
      );
      await txn.update(
        'channels',
        {'owner_user_id': userId},
        where: 'channel_id = ?',
        whereArgs: [channelId],
      );
    });
    _notify(
      role == 'owner'
          ? const {'channel_members', 'channels'}
          : const {'channel_members'},
    );
  }

  /// Local projection of a role change the local user just made — the
  /// optimistic half of `PATCH channels/{id}/members/{user_id}`. The
  /// server's re-announce lands on the same row via
  /// [upsertChannelMember].
  Future<void> setMemberRoleLocal({
    required String channelId,
    required String userId,
    required String role,
  }) async {
    await db.update(
      'channel_members',
      {'role': role},
      where: 'channel_id = ? AND user_id = ?',
      whereArgs: [channelId, userId],
    );
    _notify(const {'channel_members'});
  }

  /// Soft-delete a membership row by stamping `removed_at`. Used by the
  /// inbound ChannelMemberRemoved handler (SYNC_PROTOCOL.md §10.2). The
  /// channel itself is untouched — see [tombstoneChannel] for the
  /// self-removal case where the local user has been kicked.
  Future<void> removeChannelMember({
    required String channelId,
    required String userId,
    required int removedAtMs,
  }) async {
    await db.update(
      'channel_members',
      {'removed_at': removedAtMs},
      where: 'channel_id = ? AND user_id = ?',
      whereArgs: [channelId, userId],
    );
    _notify(const {'channel_members'});
  }

  /// Mark a channel tombstoned without dropping the row or its members:
  /// a group its owner deleted (decision 9). The chat-list query filters
  /// on `tombstoned = 0` so the channel disappears from the UI, while
  /// history remains queryable for diagnostic / undo paths. Leaving, or
  /// being removed, does not tombstone: that chat stays, read only.
  Future<void> tombstoneChannel(String channelId) async {
    await db.update(
      'channels',
      {'tombstoned': 1},
      where: 'channel_id = ?',
      whereArgs: [channelId],
    );
    _notify(const {'channels'});
  }

  /// Apply a server-fanned `ChannelEdited` to the local channel row.
  ///
  /// Same proto3-`optional` shape as [applyProfileEdit]: each field is a
  /// `($PresentField, value)` tuple — `null` for the outer field means
  /// "the proto didn't carry this field; leave it alone." A
  /// present-but-empty string writes NULL to the column (matches the
  /// "user cleared the avatar" semantics from `ChannelEdited`'s proto-
  /// `optional` fields).
  ///
  /// If the channel row doesn't exist locally, this is a no-op —
  /// `ChannelCreated` is responsible for materializing channels; an edit
  /// on its own shouldn't conjure a row with mostly-null bookkeeping.
  Future<void> applyChannelEdit({
    required String channelId,
    ({String? value})? name,
    ({String? value})? avatarUrl,
    required int editedAtMs,
  }) async {
    final existing = await db.query(
      'channels',
      columns: const ['channel_id'],
      where: 'channel_id = ?',
      whereArgs: [channelId],
      limit: 1,
    );
    if (existing.isEmpty) return;
    final updates = <String, Object?>{};
    if (name != null) updates['name'] = name.value;
    if (avatarUrl != null) updates['avatar_url'] = avatarUrl.value;
    if (updates.isEmpty) return;
    await db.update(
      'channels',
      updates,
      where: 'channel_id = ?',
      whereArgs: [channelId],
    );
    _notify(const {'channels'});
  }

  /// Apply a server-fanned `ChannelDeleted` — flip `tombstoned=1` so the
  /// chat-list query (which filters on `tombstoned=0`) drops the row.
  /// Membership rows stay intact so a re-create wouldn't lose history.
  /// No-op if the channel row doesn't exist locally.
  Future<void> applyChannelDelete({
    required String channelId,
    required int deletedAtMs,
  }) async {
    final existing = await db.query(
      'channels',
      columns: const ['channel_id'],
      where: 'channel_id = ?',
      whereArgs: [channelId],
      limit: 1,
    );
    if (existing.isEmpty) return;
    await tombstoneChannel(channelId);
  }

  /// Active members of [channelId], left-joined with `contacts` so the
  /// caller has a display name and avatar in one shot. Owner first, then
  /// alphabetical by resolved name with userId as tiebreaker.
  Future<List<ChannelMemberRow>> fetchChannelMembers(String channelId) async {
    final rows = await db.rawQuery(
      '''
      SELECT cm.channel_id, cm.user_id, cm.role, cm.joined_at,
             ct.username, ct.display_name, ct.avatar_url, ct.status_text,
             ct.phone_hash, ct.contact_book_name, ct.last_refreshed_ms
      FROM channel_members cm
      LEFT JOIN contacts ct ON ct.user_id = cm.user_id
      WHERE cm.channel_id = ? AND cm.removed_at IS NULL
      ORDER BY (cm.role = 'owner') DESC,
               COALESCE(ct.contact_book_name, ct.display_name, ct.username, cm.user_id)
                 COLLATE NOCASE
      ''',
      [channelId],
    );
    return rows.map((r) {
      final hasContact = r['last_refreshed_ms'] != null;
      return ChannelMemberRow(
        channelId: r['channel_id'] as String,
        userId: r['user_id'] as String,
        role: r['role'] as String,
        joinedAt: r['joined_at'] as int,
        contact: hasContact
            ? ContactRow(
                userId: r['user_id'] as String,
                username: r['username'] as String?,
                displayName: r['display_name'] as String?,
                avatarUrl: r['avatar_url'] as String?,
                statusText: r['status_text'] as String?,
                phoneHash: r['phone_hash'] as String?,
                contactBookName: r['contact_book_name'] as String?,
                lastRefreshedMs: r['last_refreshed_ms'] as int,
              )
            : null,
      );
    }).toList();
  }

  /// Substring search within a single channel's messages. Case-insensitive
  /// `LIKE` over `body`; tombstoned rows excluded. Newest-first in
  /// channel order ([_newestFirst]). [query] is wrapped in `%…%` after
  /// stripping any SQL wildcards so user input can't broaden the match.
  Future<List<MessageRow>> searchChannelMessages({
    required String channelId,
    required String query,
    int limit = kChatInfoRows,
  }) async {
    final cleaned = query.replaceAll(RegExp(r'[%_]'), '').trim();
    if (cleaned.isEmpty) return const [];
    final rows = await db.rawQuery(
      '''
      SELECT * FROM messages
      WHERE channel_id = ?
        AND tombstoned = 0
        AND body IS NOT NULL
        AND content_type IS NOT '$kGroupEventType'
        AND body LIKE ? COLLATE NOCASE
      ORDER BY $_newestFirst
      LIMIT ?
      ''',
      [channelId, '%$cleaned%', limit],
    );
    return rows.map(_rowToMessage).toList();
  }

  /// [searchChannelMessages] across every chat: the home screen's search.
  /// Newest first, the same exclusions.
  Future<List<MessageRow>> searchMessages({
    required String query,
    int limit = 100,
  }) async {
    final cleaned = query.replaceAll(RegExp(r'[%_]'), '').trim();
    if (cleaned.isEmpty) return const [];
    final rows = await db.rawQuery(
      '''
      SELECT * FROM messages
      WHERE tombstoned = 0
        AND body IS NOT NULL
        AND content_type IS NOT '$kGroupEventType'
        AND body LIKE ? COLLATE NOCASE
      ORDER BY $_newestFirst
      LIMIT ?
      ''',
      ['%$cleaned%', limit],
    );
    return rows.map(_rowToMessage).toList();
  }

  // --- UI reactive queries ----------------------------------------------
  //
  // These power the chat-list and chat-screen reactive streams
  // (`watchChannelList` / `watchChannelMessages`). They run the queries
  // in SPIKE_A_SCHEMA.md §13.1 and §13.2 verbatim. Watchers re-select
  // on every write to the relevant tables; coalescing/filtering is
  // deliberately pushed to the caller (`.distinct()` in Flutter land).

  /// §13.1 — Chat list hot path.
  ///
  /// Newest-first by `last_activity_ms`. A channel that has never had a
  /// message (NULL `last_message_id`) stays off the chat list — it's
  /// still reachable via the Groups tab in the new-chat picker. The
  /// chat list is "active conversations," not "all channels."
  ///
  /// LEFT JOIN, so a chat whose history was cleared stays listed with
  /// an empty preview (WhatsApp's Clear chat): [clearChannelMessages]
  /// leaves its `last_message_id` dangling and the next message
  /// re-points it. "Delete chat" hides the row through
  /// `deleted_locally` instead.
  Future<List<ChannelListEntry>> fetchChannelList({int limit = 100}) async {
    final rows = await db.rawQuery(
      '''
      SELECT c.channel_id, c.kind, c.name,
             -- a DM has no photo of its own: it wears the peer's
             CASE WHEN c.kind = 'one_to_one' THEN ct.avatar_url
             ELSE c.avatar_url END AS avatar_url,
             c.last_activity_ms, c.unread_count,
             ct.username AS peer_username,
             ct.display_name AS peer_display_name,
             ct.contact_book_name AS peer_contact_book_name,
             ct.user_id AS peer_user_id, $_soloMember AS solo_member,
             c.pinned, c.muted_until_ms,
             m.body AS last_message_preview,
             m.content_type AS last_message_content_type,
             m.attachments IS NOT NULL AS last_message_has_attachment,
             m.author_user_id AS last_message_author,
             m.tombstoned AS last_message_tombstoned,
             EXISTS (SELECT 1 FROM outbound_ops o
                     WHERE o.target_channel_id = c.channel_id
                       AND o.status = 'dead_letter') AS has_failed_op
      FROM channels c
      LEFT JOIN contacts ct ON ct.user_id = $_dmPeer
      LEFT JOIN messages m ON m.message_id = c.last_message_id
      WHERE c.last_message_id IS NOT NULL
        AND c.tombstoned = 0 AND c.deleted_locally = 0
      ORDER BY c.pinned DESC, c.last_activity_ms DESC
      LIMIT ?
      ''',
      [selfUserId ?? '', limit],
    );
    return rows.map(_rowToChannelListEntry).toList();
  }

  /// Reactive wrapper over [fetchChannelList]. Emits on subscribe and
  /// every time the `channels` or `messages` tables change.
  ///
  /// Uses an explicit StreamController rather than `async*` so that
  /// `cancel()` on the subscription promptly tears down the
  /// [tableChanges] listener. The async-generator shape has known
  /// cancel-hang issues that bit `watchFailures` earlier in the spike.
  Stream<List<ChannelListEntry>> watchChannelList({int limit = 100}) {
    late StreamController<List<ChannelListEntry>> controller;
    StreamSubscription<Set<String>>? changeSub;

    Future<void> emit() =>
        _safeEmit(controller, () => fetchChannelList(limit: limit));

    controller = StreamController<List<ChannelListEntry>>(
      onListen: () {
        changeSub = tableChanges.listen((tables) {
          if (tables.contains('channels') ||
              tables.contains('messages') ||
              tables.contains('contacts') ||
              tables.contains('outbound_ops')) {
            emit();
          }
        });
        emit();
      },
      onCancel: () async {
        await changeSub?.cancel();
        changeSub = null;
      },
    );
    return controller.stream;
  }

  /// Watchers whose re-query is in flight, each with whether another
  /// change came in meanwhile ([_safeEmit]).
  final Map<StreamController<Object?>, bool> _requerying = {};

  /// Re-query and emit, unless the stream or the database went away
  /// while the query was in flight.
  ///
  /// Closing a store that still has live watchers is ordinary teardown
  /// — on logout, or at the end of a test — but the queued re-query
  /// has already been handed to sqflite by then, and it comes back as
  /// "This database has already been closed". Surfacing that as a
  /// stream error would make every watcher's last act an error the
  /// caller has no way to act on.
  ///
  /// Changes that come while a query runs make one more query after it,
  /// not one each: a sync catching up writes message after message, and
  /// a list on screen re-rendered for every one of them, rows hopping
  /// through each state in between.
  Future<void> _safeEmit<T>(
    StreamController<T> controller,
    Future<T> Function() query,
  ) async {
    if (_requerying.containsKey(controller)) {
      _requerying[controller] = true;
      return;
    }
    try {
      do {
        _requerying[controller] = false;
        if (controller.isClosed || !db.isOpen) return;
        try {
          final result = await query();
          if (!controller.isClosed) controller.add(result);
        } on DatabaseException {
          if (db.isOpen) rethrow;
        }
      } while (_requerying[controller] ?? false);
    } finally {
      _requerying.remove(controller);
    }
  }

  /// §13.2 — Channel chat view, newest-first (tombstoned rows included).
  ///
  /// Channel order is [_newestFirst]: locally pending rows (no server
  /// timestamp yet) sit on top, matching WhatsApp/Signal UX.
  ///
  /// Tombstoned rows are included: the chat view renders them as
  /// "This message was deleted" (V3_ARCHITECTURE decision 11) rather
  /// than silently closing the gap, and a row inside its Undo window
  /// has to stay addressable. Callers that want only live messages
  /// filter on [MessageRow.tombstoned].
  ///
  /// Reactions ride along in one correlated subquery instead of a
  /// second stream, packed as `user_id US emoji` pairs separated by RS
  /// (both control characters, so neither can occur in an emoji or a
  /// user_id).
  Future<List<MessageRow>> fetchChannelMessages(
    String channelId, {
    int limit = 200,
    int skip = 0,
  }) async {
    final rows = await db.rawQuery(
      '''
      SELECT m.*,
             (SELECT group_concat(r.user_id || char(31) || r.emoji, char(30))
                FROM reactions r
               WHERE r.message_id = m.message_id) AS reactions,
             (SELECT group_concat(e.user_id || char(31) || e.going, char(30))
                FROM event_rsvps e
               WHERE e.message_id = m.message_id) AS rsvps
      FROM messages m
      WHERE m.channel_id = ?
      ORDER BY $_newestFirst
      LIMIT ? OFFSET ?
      ''',
      [channelId, limit, skip],
    );
    return rows.map(_rowToMessage).toList();
  }

  /// How many messages in [messageId]'s chat are newer than it, as
  /// [fetchChannelMessages] orders them; null when it is gone.
  Future<int?> messageIndex(String messageId) async {
    const at = 'COALESCE(server_timestamp_ms, 9223372036854775807)';
    final m = await db.rawQuery(
        'SELECT channel_id, $at AS at FROM messages WHERE message_id = ?',
        [messageId]);
    if (m.isEmpty) return null;
    final r = await db.rawQuery(
        'SELECT COUNT(*) AS n FROM messages WHERE channel_id = ? '
        'AND ($at, message_id) > (?, ?)',
        [m.single['channel_id'], m.single['at'], messageId]);
    return r.single['n'] as int;
  }

  /// Reactive wrapper over [fetchChannelMessages]. Emits on subscribe
  /// and every time `messages` or `reactions` changes.
  ///
  /// Pass a [window] to make the page size growable — "load older"
  /// calls [MessageWindow.grow], which re-runs this same query on this
  /// same subscription. [limit] is the fixed fallback when there is no
  /// window.
  Stream<List<MessageRow>> watchChannelMessages(
    String channelId, {
    int limit = 200,
    MessageWindow? window,
  }) {
    late StreamController<List<MessageRow>> controller;
    StreamSubscription<Set<String>>? changeSub;

    Future<void> emit() => _safeEmit(
        controller,
        () => fetchChannelMessages(channelId,
            limit: window?.limit ?? limit, skip: window?.skip ?? 0));

    controller = StreamController<List<MessageRow>>(
      onListen: () {
        window?.onGrow = () => emit();
        changeSub = tableChanges.listen((tables) {
          if (tables.contains('messages') ||
              tables.contains('reactions') ||
              tables.contains('event_rsvps')) {
            emit();
          }
        });
        emit();
      },
      onCancel: () async {
        window?.onGrow = null;
        await changeSub?.cancel();
        changeSub = null;
      },
    );
    return controller.stream;
  }

  /// §10 — local read marker advance on channel open.
  ///
  /// Resets `unread_count` to 0 and parks `last_read_message_id` at
  /// the newest non-tombstoned message in the channel. Both writes in
  /// a single transaction so a crash mid-update doesn't leave a stale
  /// read marker pointing at a message that's now behind the visible
  /// window.
  Future<void> markChannelRead(String channelId, int nowMs) async {
    await db.transaction((txn) async {
      final latest = await txn.rawQuery(
        '''
        SELECT message_id FROM messages
        WHERE channel_id = ? AND tombstoned = 0
        ORDER BY $_newestFirst
        LIMIT 1
        ''',
        [channelId],
      );
      final latestId =
          latest.isEmpty ? null : latest.single['message_id'] as String?;

      await txn.update(
        'channels',
        {
          'unread_count': 0,
          if (latestId != null) 'last_read_message_id': latestId,
        },
        where: 'channel_id = ?',
        whereArgs: [channelId],
      );
    });
    _notify(const {'channels'});
  }

  /// Latest message in [channelId] NOT authored by [localUserId], with
  /// its server timestamp — the marker of an outbound read or delivery
  /// receipt. Returns null when the channel is empty or only has the
  /// local user's messages.
  Future<({String messageId, int serverTimestampMs})?> latestPeerMessage({
    required String channelId,
    required String localUserId,
  }) async {
    final rows = await db.rawQuery(
      '''
      SELECT message_id, server_timestamp_ms FROM messages
      WHERE channel_id = ? AND tombstoned = 0 AND author_user_id != ?
        AND content_type IS NOT '$kGroupEventType' AND $_notImported
      ORDER BY $_newestFirst
      LIMIT 1
      ''',
      [channelId, localUserId],
    );
    if (rows.isEmpty) return null;
    return (
      messageId: rows.single['message_id'] as String,
      serverTimestampMs: rows.single['server_timestamp_ms'] as int? ?? 0,
    );
  }

  /// Wipe every message row in [channelId] without touching the channel
  /// itself or its membership. Resets `unread_count` and
  /// `last_read_message_id` but leaves `last_message_id` pointing at
  /// the erased row: that keeps the chat in [fetchChannelList] with an
  /// empty preview, instead of dropping it like a channel that never
  /// had a message. The next message re-points it.
  Future<void> clearChannelMessages(String channelId) async {
    await db.transaction((txn) async {
      await txn.delete(
        'messages',
        where: 'channel_id = ?',
        whereArgs: [channelId],
      );
      await txn.update(
        'channels',
        {
          'last_read_message_id': null,
          'unread_count': 0,
        },
        where: 'channel_id = ?',
        whereArgs: [channelId],
      );
    });
    _notify(const {'messages', 'channels'});
  }

  /// Owner "Delete group" (decision 9) — the optimistic local half of
  /// `DELETE /v3.0/channels/{id}`. Tombstones rather than hard-deletes,
  /// exactly like the inbound `ChannelDeleted` this action will fan to
  /// everyone else ([applyChannelDelete]), so the owner's own copy of
  /// that fanout is a no-op instead of resurrecting anything. Throws on
  /// a non-group channel: DM channels cannot be deleted.
  Future<void> deleteGroupLocal(String channelId) async {
    final rows = await db.query(
      'channels',
      columns: const ['kind'],
      where: 'channel_id = ?',
      whereArgs: [channelId],
      limit: 1,
    );
    if (rows.isEmpty) return;
    final kind = rows.single['kind'] as String;
    if (kind != 'group') {
      throw StateError(
        'deleteGroupLocal called on non-group channel ($kind). '
        'DM channels cannot be deleted — clear messages instead.',
      );
    }
    await tombstoneChannel(channelId);
  }

  /// Local-only pin flag — V3_ARCHITECTURE decision 3 offline matrix.
  /// Pinned channels sort first in [fetchChannelList]. No outbound op.
  Future<void> setChannelPinned(String channelId, bool pinned) async {
    await db.update(
      'channels',
      {'pinned': pinned ? 1 : 0},
      where: 'channel_id = ?',
      whereArgs: [channelId],
    );
    _notify(const {'channels'});
  }

  /// Local-only mute — `null` clears it, a far-future epoch-ms value is
  /// the mute sheet's "Always". Push gating against this column is
  /// server-side work (V3_RELEASE_PLAN open item 13); today it only
  /// drives the UI.
  Future<void> setChannelMuted(String channelId, int? untilMs) async {
    await db.update(
      'channels',
      {'muted_until_ms': untilMs},
      where: 'channel_id = ?',
      whereArgs: [channelId],
    );
    _notify(const {'channels'});
  }

  /// "Delete chat" — local-only, and never a leave. Erases history and hides the row from the chat
  /// list (`deleted_locally`; a cleared chat alone stays listed); the
  /// channel row, its membership and its place in the Groups listing
  /// all survive, and the next message in either direction clears
  /// `deleted_locally` and brings the chat back.
  Future<void> deleteChatLocal(String channelId) async {
    // Hidden first, so the clear's notify never lists it emptied.
    await db.update(
      'channels',
      {'deleted_locally': 1},
      where: 'channel_id = ?',
      whereArgs: [channelId],
    );
    await clearChannelMessages(channelId);
  }

  /// Photos and videos in [channelId], in channel order
  /// ([_newestFirst]) — the "Media" tab of "Media, links and docs".
  Future<List<MessageRow>> fetchChannelMedia(
    String channelId, {
    int limit = kChatInfoRows,
  }) async {
    final rows = await db.query(
      'messages',
      where: "channel_id = ? AND tombstoned = 0 "
          "AND (content_type LIKE 'image/%' OR content_type LIKE 'video/%')",
      whereArgs: [channelId],
      orderBy: _newestFirst,
      limit: limit,
    );
    return rows.map(_rowToMessage).toList();
  }

  /// Documents in [channelId], in channel order — the "Docs" tab: any
  /// attachment that is neither media nor a voice note ([kVoiceNoteType]),
  /// so audio files are in it, as on WhatsApp.
  Future<List<MessageRow>> fetchChannelFiles(
    String channelId, {
    int limit = kChatInfoRows,
  }) async {
    final rows = await db.query(
      'messages',
      where: "channel_id = ? AND tombstoned = 0 AND attachments IS NOT NULL "
          "AND (content_type IS NULL OR (content_type NOT LIKE 'image/%' "
          "AND content_type NOT LIKE 'video/%' AND content_type != ?))",
      whereArgs: [channelId, kVoiceNoteType],
      orderBy: _newestFirst,
      limit: limit,
    );
    return rows.map(_rowToMessage).toList();
  }

  /// Secure messages in [channelId] (decision 222), newest first — the
  /// "Secure" tab. Their rows hold the title at most, never the secret.
  Future<List<MessageRow>> fetchChannelSecure(
    String channelId, {
    int limit = 200,
  }) async {
    final rows = await db.query(
      'messages',
      where: 'channel_id = ? AND tombstoned = 0 AND content_type = ?',
      whereArgs: [channelId, kSecureType],
      orderBy: _newestFirst,
      limit: limit,
    );
    return rows.map(_rowToMessage).toList();
  }

  /// An http(s) URL in message text, less trailing punctuation: `see
  /// https://x.dev.` links `https://x.dev`.
  static final RegExp linkPattern = RegExp(
    r'''https?://[^\s<>"']*[^\s<>"'.,;:!?)\]]''',
    caseSensitive: false,
  );

  /// Text messages and captions in [channelId] that carry an http(s)
  /// URL, in channel order — the "Links" tab. SQL only prefilters on
  /// `http`; [linkPattern] decides. Contact, location and event bodies
  /// are structured text rather than chat, so only plain text counts.
  ///
  /// ponytail: [limit] caps the candidates, so a chat full of "http"
  /// bodies with no real link can return fewer; filter in SQL (a
  /// REGEXP function) if that ever shows.
  Future<List<MessageRow>> fetchChannelLinks(
    String channelId, {
    int limit = kChatInfoRows,
  }) async {
    final rows = await db.query(
      'messages',
      where: "channel_id = ? AND tombstoned = 0 AND body LIKE '%http%' "
          "AND (attachments IS NOT NULL "
          "OR COALESCE(content_type, 'text/plain') = 'text/plain')",
      whereArgs: [channelId],
      orderBy: _newestFirst,
      limit: limit,
    );
    return rows
        .map(_rowToMessage)
        .where((m) => linkPattern.hasMatch(m.body ?? ''))
        .toList();
  }

  /// Replace a message's `attachments` BLOB in place — used once an
  /// upload completes and the placeholder local file path in the
  /// `Attachment` becomes the server-side fileId. Leaves every other
  /// column (and the message's position in the channel view) alone.
  Future<void> setMessageAttachments({
    required String messageId,
    required Uint8List attachments,
  }) async {
    await db.update(
      'messages',
      {'attachments': attachments},
      where: 'message_id = ?',
      whereArgs: [messageId],
    );
    _notify(const {'messages'});
  }

  /// Local projection of a group photo change. The server's own
  /// `ChannelEdited` fanout writes the same column for every other
  /// member; this is the editor's optimistic copy.
  Future<void> setChannelAvatar(String channelId, String? avatarUrl) async {
    await db.update(
      'channels',
      {'avatar_url': avatarUrl},
      where: 'channel_id = ?',
      whereArgs: [channelId],
    );
    _notify(const {'channels'});
  }

  /// A single channel with its local settings, for the group-info
  /// header and its "Muted until …" bar. Unlike [fetchChannelList]
  /// this does not require the channel to have messages — group info
  /// opens on empty and locally deleted groups too.
  Future<ChannelListEntry?> fetchChannel(String channelId) async {
    final rows = await db.rawQuery(
      '''
      SELECT c.channel_id, c.kind, c.name,
             -- a DM has no photo of its own: it wears the peer's
             CASE WHEN c.kind = 'one_to_one' THEN ct.avatar_url
             ELSE c.avatar_url END AS avatar_url,
             c.last_activity_ms, c.unread_count,
             ct.username AS peer_username,
             ct.display_name AS peer_display_name,
             ct.contact_book_name AS peer_contact_book_name,
             ct.user_id AS peer_user_id, $_soloMember AS solo_member,
             c.pinned, c.muted_until_ms,
             m.body AS last_message_preview,
             m.content_type AS last_message_content_type,
             m.attachments IS NOT NULL AS last_message_has_attachment,
             m.author_user_id AS last_message_author,
             m.tombstoned AS last_message_tombstoned
      FROM channels c
      LEFT JOIN contacts ct ON ct.user_id = $_dmPeer
      LEFT JOIN messages m ON m.message_id = c.last_message_id
      WHERE c.channel_id = ?
      ''',
      [selfUserId ?? '', channelId],
    );
    if (rows.isEmpty) return null;
    return _rowToChannelListEntry(rows.single);
  }

  /// Channels where the current user is an active member, optionally
  /// filtered by `kind`. Powers the Groups tab in the new-chat picker.
  /// Sort: alphabetical by name, falling back to channel_id.
  Future<List<ChannelListEntry>> fetchMemberChannels({
    required String userId,
    String? kind,
  }) async {
    final rows = await db.rawQuery(
      '''
      SELECT c.channel_id, c.kind, c.name,
             -- a DM has no photo of its own: it wears the peer's
             CASE WHEN c.kind = 'one_to_one' THEN ct.avatar_url
             ELSE c.avatar_url END AS avatar_url,
             c.last_activity_ms, c.unread_count,
             ct.username AS peer_username,
             ct.display_name AS peer_display_name,
             ct.contact_book_name AS peer_contact_book_name,
             ct.user_id AS peer_user_id, $_soloMember AS solo_member,
             c.pinned, c.muted_until_ms,
             m.body AS last_message_preview,
             m.content_type AS last_message_content_type,
             m.attachments IS NOT NULL AS last_message_has_attachment,
             m.author_user_id AS last_message_author,
             m.tombstoned AS last_message_tombstoned
      FROM channels c
      JOIN channel_members cm ON cm.channel_id = c.channel_id
        AND cm.user_id = ? AND cm.removed_at IS NULL
      LEFT JOIN contacts ct ON ct.user_id = $_dmPeer
      LEFT JOIN messages m ON m.message_id = c.last_message_id
      WHERE c.tombstoned = 0 ${kind != null ? "AND c.kind = ?" : ""}
      ORDER BY COALESCE(c.name, c.channel_id) COLLATE NOCASE
      ''',
      [userId, selfUserId ?? '', if (kind != null) kind],
    );
    return rows.map(_rowToChannelListEntry).toList();
  }

  /// Reactive wrapper over [fetchMemberChannels]. Emits when channels or
  /// channel_members change.
  Stream<List<ChannelListEntry>> watchMemberChannels({
    required String userId,
    String? kind,
  }) {
    late StreamController<List<ChannelListEntry>> controller;
    StreamSubscription<Set<String>>? changeSub;

    Future<void> emit() => _safeEmit(
        controller, () => fetchMemberChannels(userId: userId, kind: kind));

    controller = StreamController<List<ChannelListEntry>>(
      onListen: () {
        changeSub = tableChanges.listen((tables) {
          if (tables.contains('channels') ||
              tables.contains('channel_members') ||
              tables.contains('contacts')) {
            emit();
          }
        });
        emit();
      },
      onCancel: () async {
        await changeSub?.cancel();
        changeSub = null;
      },
    );
    return controller.stream;
  }

  ChannelListEntry _rowToChannelListEntry(Map<String, Object?> r) =>
      ChannelListEntry(
        channelId: r['channel_id'] as String,
        kind: r['kind'] as String,
        name: r['name'] as String?,
        avatarUrl: r['avatar_url'] as String?,
        lastActivityMs: r['last_activity_ms'] as int,
        unreadCount: r['unread_count'] as int,
        pinned: ((r['pinned'] as int?) ?? 0) != 0,
        mutedUntilMs: r['muted_until_ms'] as int?,
        hasFailedOp: ((r['has_failed_op'] as int?) ?? 0) != 0,
        lastMessagePreview: r['last_message_preview'] as String?,
        lastMessageContentType: r['last_message_content_type'] as String?,
        lastMessageHasAttachment: r['last_message_has_attachment'] == 1,
        lastMessageAuthor: r['last_message_author'] as String?,
        lastMessageTombstoned:
            ((r['last_message_tombstoned'] as int?) ?? 0) != 0,
        // Only the `one_to_one` subqueries above ever produce a peer;
        // the AUTH_CONTRACT §2.4 resolution itself stays in
        // ContactRow.displayLabel, this just supplies it the row.
        notes: selfUserId != null && r['solo_member'] == selfUserId,
        peerContact: r['peer_user_id'] == null
            ? null
            : ContactRow(
                userId: r['peer_user_id'] as String,
                username: r['peer_username'] as String?,
                displayName: r['peer_display_name'] as String?,
                contactBookName: r['peer_contact_book_name'] as String?,
                lastRefreshedMs: 0,
              ),
      );

  // --- Local message mutations (§5.3 + V3_ARCHITECTURE decision 11) ------

  /// Optimistic local edit. Snapshots the pre-edit body into
  /// `rollback_body` (keeping the oldest snapshot if an earlier edit is
  /// still in flight, so a rollback lands on the last server-known
  /// text) and enqueues [op] in the same transaction.
  ///
  /// The body it replaces is kept as an earlier version (decision 222),
  /// marked with [op] so a rollback takes it back. `last_edit_ms` is the
  /// time the new body was written: now, then the ACK's time
  /// ([applyMessageOpAck]); a peer's comes from its edit's server time.
  Future<void> enqueueMessageEdit({
    required String messageId,
    required String newBody,
    required OutboundOpRow op,
    required int nowMs,
  }) async {
    await db.transaction((txn) async {
      await txn.rawInsert(_keepVersionSql, [op.opId, messageId]);
      await txn.rawUpdate(
        'UPDATE messages '
        '   SET rollback_body = COALESCE(rollback_body, body), '
        '       body = ?, is_edited = 1, last_edit_ms = ?, '
        '       state_updated_at = ? '
        ' WHERE message_id = ?',
        [newBody, nowMs, nowMs, messageId],
      );
      await txn.insert('outbound_ops', _outboundOpToRow(op));
    });
    _notify(const {'messages', 'outbound_ops'});
  }

  /// Decision 11 step 1 — tombstone locally and open the Undo window.
  /// Nothing is enqueued yet: an Undo inside the window costs no op at
  /// all. The body is kept so [undoTombstone] (or a rejected delete)
  /// can put the message back; [applyMessageOpAck] clears it once the
  /// delete is the server's problem.
  Future<void> beginTombstone({
    required String messageId,
    required int pendingUntilMs,
    required int nowMs,
  }) async {
    await db.update(
      'messages',
      {
        'tombstoned': 1,
        'tombstone_pending_until': pendingUntilMs,
        'state_updated_at': nowMs,
      },
      where: 'message_id = ?',
      whereArgs: [messageId],
    );
    _notify(const {'messages'});
  }

  /// Undo inside the window — the message comes back untouched.
  Future<void> undoTombstone({
    required String messageId,
    required int nowMs,
  }) async {
    await db.update(
      'messages',
      {
        'tombstoned': 0,
        'tombstone_pending_until': null,
        'state_updated_at': nowMs,
      },
      where: 'message_id = ? AND tombstone_pending_until IS NOT NULL',
      whereArgs: [messageId],
    );
    _notify(const {'messages'});
  }

  /// Decision 11 step 2 — the window elapsed: clear the pending marker
  /// and enqueue the MESSAGE_DELETE op atomically.
  ///
  /// The `tombstone_pending_until IS NOT NULL` guard is what makes the
  /// commit and an Undo racing it resolve deterministically: whichever
  /// runs first wins, and a commit that loses enqueues nothing.
  /// Returns true iff the op was enqueued.
  Future<bool> commitTombstone({
    required String messageId,
    required OutboundOpRow op,
  }) async {
    var committed = false;
    await db.transaction((txn) async {
      final n = await txn.update(
        'messages',
        {'tombstone_pending_until': null},
        where: 'message_id = ? AND tombstone_pending_until IS NOT NULL',
        whereArgs: [messageId],
      );
      if (n == 0) return;
      await txn.insert('outbound_ops', _outboundOpToRow(op));
      committed = true;
    });
    if (committed) _notify(const {'messages', 'outbound_ops'});
    return committed;
  }

  /// Message ids in [channelId] whose Undo window has already elapsed —
  /// the app was killed, or the user navigated away, before the commit
  /// timer fired. Swept on chat open.
  Future<List<String>> expiredTombstones({
    required String channelId,
    required int nowMs,
  }) async {
    final rows = await db.query(
      'messages',
      columns: const ['message_id'],
      where: 'channel_id = ? AND tombstone_pending_until IS NOT NULL '
          'AND tombstone_pending_until <= ?',
      whereArgs: [channelId, nowMs],
    );
    return rows.map((r) => r['message_id'] as String).toList();
  }

  /// "Delete for me" (decision 222): the rows go from this phone only and
  /// nothing is sent; their reactions go with them. Each chat's preview
  /// moves to the message before; a chat left with none keeps pointing at
  /// the erased row, so it stays listed as after Clear chat.
  Future<void> deleteMessagesLocal(List<String> messageIds) async {
    if (messageIds.isEmpty) return;
    final marks = List.filled(messageIds.length, '?').join(', ');
    await db.transaction((txn) async {
      final channels = await txn.query('messages',
          distinct: true,
          columns: const ['channel_id'],
          where: 'message_id IN ($marks)',
          whereArgs: messageIds);
      // Decision 305: a deleted message of ours is never recovered.
      await txn.rawUpdate('''
        UPDATE channels
           SET local_cut_ms = MAX(COALESCE(local_cut_ms, 0), COALESCE(
                 (SELECT MAX(server_timestamp_ms) FROM messages
                   WHERE channel_id = channels.channel_id
                     AND message_id IN ($marks)), 0))
         WHERE channel_id IN
               (SELECT channel_id FROM messages WHERE message_id IN ($marks))
      ''', [...messageIds, ...messageIds]);
      await txn.delete('messages',
          where: 'message_id IN ($marks)', whereArgs: messageIds);
      for (final c in channels) {
        await txn.rawUpdate('''
          UPDATE channels
             SET last_message_id = COALESCE(
                   (SELECT message_id FROM messages
                     WHERE channel_id = channels.channel_id
                     ORDER BY $_newestFirst LIMIT 1),
                   last_message_id)
           WHERE channel_id = ?''', [c['channel_id']]);
      }
    });
    _notify(const {'messages', 'reactions', 'channels'});
  }

  /// Decision 222: empty every timed message whose time is up (server
  /// time plus timer, by this phone's clock). Its content, reactions,
  /// versions and answers go; the row stays as a [kExpiredType] tombstone,
  /// "This message expired", and an unread one stops counting. Returns the
  /// chats it touched.
  Future<Set<String>> deleteExpiredMessages({
    required int nowMs,
    required String localUserId,
  }) async {
    final touched = <String>{};
    await db.transaction((txn) async {
      final rows = await txn.rawQuery('''
        SELECT m.message_id, m.channel_id,
               m.author_user_id != ? AND m.server_timestamp_ms > COALESCE(
                 (SELECT r.server_timestamp_ms FROM messages r
                   WHERE r.message_id = c.last_read_message_id), 0) AS unread
          FROM messages m JOIN channels c ON c.channel_id = m.channel_id
         WHERE m.timer_sec IS NOT NULL AND m.tombstoned = 0
           AND m.server_timestamp_ms + m.timer_sec * 1000 <= ?''',
          [localUserId, nowMs]);
      for (final r in rows) {
        final id = [r['message_id']];
        await txn.update(
          'messages',
          {
            'tombstoned': 1,
            'body': null,
            'content_type': kExpiredType,
            'attachments': null,
            'secure': null,
            'link_preview': null,
            'rollback_body': null,
            'starred_at': null,
            'state_updated_at': nowMs,
          },
          where: 'message_id = ?',
          whereArgs: id,
        );
        for (final t in const ['reactions', 'message_versions', 'event_rsvps']) {
          await txn.delete(t, where: 'message_id = ?', whereArgs: id);
        }
        touched.add(r['channel_id'] as String);
        if (r['unread'] == 1) {
          await txn.rawUpdate(
              'UPDATE channels SET unread_count = MAX(unread_count - 1, 0) '
              'WHERE channel_id = ?',
              [r['channel_id']]);
        }
      }
    });
    if (touched.isNotEmpty) {
      _notify(const {'messages', 'reactions', 'channels'});
    }
    return touched;
  }

  /// When the next timed message's time is up; null when none waits.
  Future<int?> nextExpiryMs() async => (await db.rawQuery(
          'SELECT MIN(server_timestamp_ms + timer_sec * 1000) AS at '
          'FROM messages WHERE timer_sec IS NOT NULL AND tombstoned = 0 '
          'AND server_timestamp_ms IS NOT NULL'))
      .single['at'] as int?;

  /// Optimistic local reaction toggle plus its outbound op, in one
  /// transaction. Mirrors [applyInboundReactionAdd] /
  /// [applyInboundReactionRemove] for the local user.
  Future<void> enqueueReaction({
    required String messageId,
    required String userId,
    required String emoji,
    required bool add,
    required OutboundOpRow op,
    required int nowMs,
  }) async {
    await db.transaction((txn) async {
      if (add) {
        await txn.rawInsert(
          'INSERT OR IGNORE INTO reactions '
          '(message_id, user_id, emoji, added_at) VALUES (?, ?, ?, ?)',
          [messageId, userId, emoji, nowMs],
        );
      } else {
        await txn.delete(
          'reactions',
          where: 'message_id = ? AND user_id = ? AND emoji = ?',
          whereArgs: [messageId, userId, emoji],
        );
      }
      await txn.insert('outbound_ops', _outboundOpToRow(op));
    });
    _notify(const {'reactions', 'outbound_ops'});
  }

  /// ACK for an op that does NOT own a message's lifecycle — a REST
  /// write, or an edit / delete / reaction on a row that is already
  /// `sent`. Drops the op row and finalizes the local projection:
  /// an edit's rollback snapshot is no longer needed (and its edit
  /// time is now known), and a delete's content can finally go.
  ///
  /// Unlike [applyAckSuccess] this never writes `server_timestamp_ms` —
  /// stamping an edit's timestamp onto its target would reorder the
  /// message in the channel view.
  Future<void> applyMessageOpAck({
    required String opId,
    required String kind,
    required String? messageId,
    required int nowMs,
  }) async {
    await db.transaction((txn) async {
      await txn.delete('outbound_ops', where: 'op_id = ?', whereArgs: [opId]);
      if (messageId == null) return;
      switch (kind) {
        case OpKind.messageEdit:
          await txn.update(
            'messages',
            {'rollback_body': null, 'last_edit_ms': nowMs},
            where: 'message_id = ?',
            whereArgs: [messageId],
          );
        case OpKind.messageDelete:
          await txn.update(
            'messages',
            {
              'body': null,
              'content_type': null,
              'attachments': null,
              'secure': null,
              'link_preview': null,
              'rollback_body': null,
            },
            where: 'message_id = ?',
            whereArgs: [messageId],
          );
          await txn.delete('message_versions',
              where: 'message_id = ?', whereArgs: [messageId]);
      }
    });
    _notify(const {'outbound_ops', 'messages'});
  }

  /// Message info (SYNC_PROTOCOL §25.2): [userId]'s receipt for
  /// [channelId] moved their marker to [upTo], taken by the server at
  /// [atMs]. Kept unless an earlier one already covered as much (a read
  /// covers a delivery too).
  Future<void> recordReceipt({
    required String channelId,
    required String userId,
    required bool read,
    required int upTo,
    required int atMs,
  }) async {
    final kind = read ? 1 : 0;
    await db.rawInsert(
      '''
      INSERT INTO receipt_marks (channel_id, user_id, read, up_to, at_ms)
      SELECT ?, ?, ?, ?, ?
       WHERE EXISTS (SELECT 1 FROM channels WHERE channel_id = ?)
         AND NOT EXISTS (SELECT 1 FROM receipt_marks
                          WHERE channel_id = ? AND user_id = ? AND read >= ?
                            AND up_to >= ? AND at_ms <= ?)
      ''',
      [channelId, userId, kind, upTo, atMs, channelId, channelId, userId,
          kind, upTo, atMs],
    );
    _notify(const {'receipt_marks'});
  }

  /// Message info (SYNC_PROTOCOL §25.2) for our own [messageId]: each
  /// other member it went to, and when they got and read it. In a group,
  /// decision 202's members: in it now, and since before it was sent.
  /// Empty until it is sent.
  Future<List<MessageReceipt>> fetchMessageReceipts(
      String messageId, String selfUserId) async {
    String firstMark(String extra, String marker) => '''
      CASE WHEN COALESCE(cm.$marker, 0) >= m.server_timestamp_ms THEN
        COALESCE((SELECT MIN(r.at_ms) FROM receipt_marks r
                   WHERE r.channel_id = m.channel_id AND r.user_id = cm.user_id
                     AND r.up_to >= m.server_timestamp_ms $extra), 0)
      END''';
    final rows = await db.rawQuery(
      '''
      SELECT cm.user_id,
             ${firstMark('', 'delivered_up_to')} AS delivered_at,
             ${firstMark('AND r.read = 1', 'read_up_to')} AS read_at
        FROM messages m
        JOIN channels c ON c.channel_id = m.channel_id
        JOIN channel_members cm ON cm.channel_id = m.channel_id
       WHERE m.message_id = ? AND m.server_timestamp_ms IS NOT NULL
         AND cm.user_id != ? AND cm.removed_at IS NULL
         AND (c.kind != 'group' OR cm.joined_at <= m.server_timestamp_ms)
       ORDER BY cm.user_id
      ''',
      [messageId, selfUserId],
    );
    return [
      for (final r in rows)
        (
          userId: r['user_id'] as String,
          deliveredAtMs: r['delivered_at'] as int?,
          readAtMs: r['read_at'] as int?,
        ),
    ];
  }

  /// Decision 222: [messageId]'s versions, newest first, the current one
  /// at the top; each with when it was written. Just the current one for
  /// a message never edited, none for one this phone does not hold.
  Future<List<MessageVersion>> fetchMessageVersions(String messageId) async {
    final m = await fetchMessage(messageId);
    if (m == null) return const [];
    final rows = await db.query('message_versions',
        where: 'message_id = ?',
        whereArgs: [messageId],
        orderBy: 'made_at_ms DESC, rowid DESC');
    return [
      (body: m.body, atMs: m.lastEditMs ?? m.displayTimestampMs),
      for (final r in rows)
        (body: r['body'] as String?, atMs: r['made_at_ms'] as int),
    ];
  }

  // --- Starred messages -------------------------------------------------
  //
  // WhatsApp's Starred messages. `messages.starred_at` is local-only,
  // like pin and mute: no outbound op, nothing to fail.

  /// Star or unstar [messageIds]. A message already starred keeps its
  /// original star time, so starring a mixed selection leaves the list
  /// order of the ones that were there.
  Future<void> setStarred(
    List<String> messageIds,
    bool starred,
    int nowMs,
  ) async {
    final marks = List.filled(messageIds.length, '?').join(', ');
    await db.update(
      'messages',
      {'starred_at': starred ? nowMs : null},
      where: 'message_id IN ($marks)'
          '${starred ? ' AND starred_at IS NULL' : ''}',
      whereArgs: messageIds,
    );
    _notify(const {'messages'});
  }

  /// Starred messages across every chat, newest star first. A deleted
  /// (tombstoned) message drops off; Undo brings it back starred.
  ///
  /// Each row carries its chat as a [ChannelListEntry] so the title
  /// goes through the same [ChannelListEntry.title] resolver as the
  /// chat list: a DM's peer contact is joined the way
  /// [fetchChannelList] picks it.
  Future<List<StarredMessage>> fetchStarredMessages() async {
    final rows = await db.rawQuery('''
      SELECT m.*, c.kind, c.name, c.last_activity_ms, c.unread_count,
             c.pinned, c.muted_until_ms,
             ct.user_id AS peer_user_id, $_soloMember AS solo_member,
             ct.username AS peer_username,
             ct.display_name AS peer_display_name,
             ct.contact_book_name AS peer_contact_book_name
      FROM messages m
      JOIN channels c ON c.channel_id = m.channel_id
      LEFT JOIN contacts ct ON ct.user_id = $_dmPeer
      WHERE m.starred_at IS NOT NULL AND m.tombstoned = 0
      ORDER BY m.starred_at DESC, $_newestFirst
      ''', [selfUserId ?? '']);
    return [
      for (final r in rows)
        (message: _rowToMessage(r), channel: _rowToChannelListEntry(r)),
    ];
  }

  /// Reactive wrapper over [fetchStarredMessages]: a star, a delete, a
  /// rename or a contact's new name all re-emit.
  Stream<List<StarredMessage>> watchStarredMessages() {
    late StreamController<List<StarredMessage>> controller;
    StreamSubscription<Set<String>>? changeSub;

    Future<void> emit() => _safeEmit(controller, fetchStarredMessages);

    controller = StreamController<List<StarredMessage>>(
      onListen: () {
        changeSub = tableChanges.listen((tables) {
          if (tables.contains('messages') ||
              tables.contains('channels') ||
              tables.contains('contacts')) {
            emit();
          }
        });
        emit();
      },
      onCancel: () async {
        await changeSub?.cancel();
        changeSub = null;
      },
    );
    return controller.stream;
  }

  // --- invites, connections, blocks (decisions 219-221) -------------------

  /// Replace everything this phone knows about invites and connections
  /// with the server's snapshot (`GET /v3.0/channels/connections`).
  Future<void> replaceConnections({
    required Iterable<String> connected,
    required Iterable<String> blocked,
    required Iterable<InviteRow> invites,
  }) async {
    await db.transaction((txn) async {
      await txn.delete('invites');
      await txn.delete('connections');
      // the row with no user: the server's word has been heard
      await txn.insert('connections', {'user_id': ''});
      final blocks = blocked.toSet();
      for (final userId in {...connected, ...blocks}) {
        await txn.insert('connections', {
          'user_id': userId,
          'connected': connected.contains(userId) ? 1 : 0,
          'blocked': blocks.contains(userId) ? 1 : 0,
        });
      }
      for (final invite in invites) {
        await txn.insert('invites', _inviteToRow(invite),
            conflictAlgorithm: ConflictAlgorithm.replace);
      }
    });
    _notify(const {'invites', 'connections'});
  }

  Future<void> putInvite(InviteRow invite) async {
    await db.insert('invites', _inviteToRow(invite),
        conflictAlgorithm: ConflictAlgorithm.replace);
    _notify(const {'invites'});
  }

  /// The invite of [toUser] in [channelId]; every one in it without.
  Future<void> removeInvites(String channelId, {String? toUser}) async {
    final removed = await db.delete(
      'invites',
      where: 'channel_id = ?${toUser == null ? '' : ' AND to_user = ?'}',
      whereArgs: [channelId, if (toUser != null) toUser],
    );
    if (removed > 0) _notify(const {'invites'});
  }

  /// Set what is given of [userId]'s row, leaving the rest.
  Future<void> setConnection(String userId,
      {bool? connected, bool? blocked}) async {
    await db.rawInsert(
        'INSERT OR IGNORE INTO connections (user_id) VALUES (?)', [userId]);
    await db.update(
      'connections',
      {
        if (connected != null) 'connected': connected ? 1 : 0,
        if (blocked != null) 'blocked': blocked ? 1 : 0,
      },
      where: 'user_id = ?',
      whereArgs: [userId],
    );
    _notify(const {'connections'});
  }

  /// Oldest first.
  Future<List<InviteRow>> fetchInvites() async => [
        for (final r in await db.query('invites', orderBy: 'created_at'))
          InviteRow(
            channelId: r['channel_id'] as String,
            toUser: r['to_user'] as String,
            fromUser: r['from_user'] as String,
            name: r['name'] as String?,
            createdAt: r['created_at'] as int,
          ),
      ];

  /// Who we are connected with.
  /// Null until the server's snapshot first lands: then everyone counts
  /// as connected, as in [peerLink].
  Future<Set<String>?> connectedUsers() async {
    final rows = await db.query('connections',
        columns: const ['user_id'], where: "connected = 1 OR user_id = ''");
    final ids = {for (final r in rows) r['user_id'] as String};
    return ids.remove('') ? ids : null;
  }

  /// Who we blocked.
  Future<Set<String>> blockedUsers() async => {
        for (final r in await db.query('connections',
            columns: const ['user_id'], where: 'blocked = 1'))
          r['user_id'] as String,
      };

  /// Where [self] stands with [peer]. Until the server's snapshot first
  /// lands ([replaceConnections]), every pair counts as connected: a chat
  /// from before invites keeps its composer offline, and the server is
  /// the one that refuses (`not_connected`).
  Future<PeerLink> peerLink(String self, String peer) async {
    final rows = await db.query('connections',
        where: 'user_id IN (?, ?)', whereArgs: [peer, '']);
    final row = rows.where((r) => r['user_id'] == peer).firstOrNull;
    final heard = rows.length > (row == null ? 0 : 1);
    final invites = await db.query('invites',
        where: '(from_user = ? AND to_user = ?) '
            'OR (from_user = ? AND to_user = ?)',
        whereArgs: [self, peer, peer, self]);
    // a group invite between the two says nothing about their 1:1
    final dm = invites.where((r) => !(r['channel_id'] as String).contains('-'));
    return (
      connected: !heard || row?['connected'] == 1,
      blocked: row?['blocked'] == 1,
      inviteSent: dm.any((r) => r['from_user'] == self),
      inviteReceived: dm.any((r) => r['from_user'] == peer),
    );
  }

  /// [fetch] now, and again after every write to one of [tables].
  Stream<T> watchTables<T>(Set<String> tables, Future<T> Function() fetch) {
    late StreamController<T> controller;
    StreamSubscription<Set<String>>? changeSub;
    Future<void> emit() => _safeEmit(controller, fetch);
    controller = StreamController<T>(
      onListen: () {
        changeSub = tableChanges.listen((changed) {
          if (changed.any(tables.contains)) emit();
        });
        emit();
      },
      onCancel: () async {
        await changeSub?.cancel();
        changeSub = null;
      },
    );
    return controller.stream;
  }

  static Map<String, Object?> _inviteToRow(InviteRow i) => {
        'channel_id': i.channelId,
        'to_user': i.toUser,
        'from_user': i.fromUser,
        'name': i.name,
        'created_at': i.createdAt,
      };

  // --- row marshalling ---------------------------------------------------

  static Map<String, Object?> _messageToRow(MessageRow m) => {
        'message_id': m.messageId,
        'channel_id': m.channelId,
        'author_user_id': m.authorUserId,
        'body': m.body,
        'content_type': m.contentType,
        'reply_to_message_id': m.replyToMessageId,
        'attachments':
            m.attachments == null ? null : Uint8List.fromList(m.attachments!),
        'forward_source': m.forwardSource == null
            ? null
            : Uint8List.fromList(m.forwardSource!),
        'client_timestamp_ms': m.clientTimestampMs,
        'server_timestamp_ms': m.serverTimestampMs,
        'message_state': m.state.wire,
        'state_updated_at': m.stateUpdatedAt,
        'is_edited': m.isEdited ? 1 : 0,
        'last_edit_ms': m.lastEditMs,
        'tombstoned': m.tombstoned ? 1 : 0,
        'tombstone_pending_until': m.tombstonePendingUntil,
        'timer_sec': m.timerSec,
        'secure': m.secure == null ? null : Uint8List.fromList(m.secure!),
        'link_preview': m.linkPreview == null
            ? null
            : Uint8List.fromList(m.linkPreview!),
      };

  static MessageRow _rowToMessage(Map<String, Object?> r) => MessageRow(
        messageId: r['message_id'] as String,
        channelId: r['channel_id'] as String,
        authorUserId: r['author_user_id'] as String,
        body: r['body'] as String?,
        contentType: r['content_type'] as String?,
        replyToMessageId: r['reply_to_message_id'] as String?,
        clientTimestampMs: r['client_timestamp_ms'] as int,
        serverTimestampMs: r['server_timestamp_ms'] as int?,
        state: MessageState.fromWire(r['message_state'] as String),
        stateUpdatedAt: r['state_updated_at'] as int,
        isEdited: (r['is_edited'] as int) != 0,
        lastEditMs: r['last_edit_ms'] as int?,
        tombstoned: (r['tombstoned'] as int) != 0,
        tombstonePendingUntil: r['tombstone_pending_until'] as int?,
        starredAtMs: r['starred_at'] as int?,
        attachments: r['attachments'] as List<int>?,
        reactions: _parseReactions(r['reactions'] as String?),
        timerSec: r['timer_sec'] as int?,
        secure: r['secure'] as List<int>?,
        linkPreview: r['link_preview'] as List<int>?,
        forwardSource: r['forward_source'] as List<int>?,
        rsvps: {
          for (final (user, going) in _parsePairs(r['rsvps'] as String?))
            user: going == '1',
        },
      );

  /// Inverse of the `group_concat` in [fetchChannelMessages]. Null for
  /// every read that doesn't select the subquery.
  static List<MessageReaction> _parseReactions(String? packed) => [
        for (final (userId, emoji) in _parsePairs(packed))
          MessageReaction(userId: userId, emoji: emoji),
      ];

  /// `a US b RS c US d` → (a, b), (c, d).
  static Iterable<(String, String)> _parsePairs(String? packed) sync* {
    if (packed == null || packed.isEmpty) return;
    for (final pair in packed.split('\u001e')) {
      final sep = pair.indexOf('\u001f');
      if (sep > 0) yield (pair.substring(0, sep), pair.substring(sep + 1));
    }
  }

  static Map<String, Object?> _outboundOpToRow(OutboundOpRow o) => {
        'op_id': o.opId,
        'transport': o.transport.wire,
        'kind': o.kind,
        'rest_method': o.restMethod,
        'rest_path': o.restPath,
        'resource_id': o.resourceId,
        'payload': Uint8List.fromList(o.payload),
        'status': o.status.wire,
        'attempts': o.attempts,
        'next_retry_at': o.nextRetryAt,
        'dispatched_at': o.dispatchedAt,
        'last_error': o.lastError,
        'acknowledged_at': o.acknowledgedAt,
        'created_at': o.createdAt,
        'target_message_id': o.targetMessageId,
        'target_channel_id': o.targetChannelId,
        'sealed_payload': o.sealedPayload == null
            ? null
            : Uint8List.fromList(o.sealedPayload!),
        'peer': o.peer,
        'retry_of': o.retryOf,
      };

  /// Drop a message row outright: an undecrypted placeholder its re-send
  /// replaced. Not for user deletes, which tombstone. The placeholder
  /// counted as unread when it came, so it stops counting as it goes:
  /// the re-send that replaces it counts the line once more. The preview
  /// moves back to the message before it, in case the re-send was no
  /// message at all (a receipt).
  Future<void> removeMessage(String messageId) async {
    await db.transaction((txn) async {
      final row = await txn.query('messages',
          columns: ['channel_id'],
          where: 'message_id = ?',
          whereArgs: [messageId]);
      if (row.isEmpty) return;
      await txn.delete('messages',
          where: 'message_id = ?', whereArgs: [messageId]);
      await txn.rawUpdate('''
        UPDATE channels
           SET unread_count = MAX(unread_count - 1, 0),
               last_message_id = (SELECT message_id FROM messages
                                   WHERE channel_id = channels.channel_id
                                   ORDER BY $_newestFirst LIMIT 1)
         WHERE channel_id = ?''', [row.first['channel_id']]);
    });
    _notify(const {'messages', 'channels'});
  }

  /// Keep the end-to-end encrypted bytes of [opId] (decision 188). Called
  /// inside the ratchet's own transaction, so the session never moves on
  /// without the row holding what it produced.
  static Future<void> storeSealedPayload(
          DatabaseExecutor txn, String opId, List<int> sealed) =>
      txn.update('outbound_ops', {'sealed_payload': Uint8List.fromList(sealed)},
          where: 'op_id = ?', whereArgs: [opId]);

  static OutboundOpRow _rowToOutboundOp(Map<String, Object?> r) => OutboundOpRow(
        opId: r['op_id'] as String,
        transport: OpTransport.fromWire(r['transport'] as String),
        kind: r['kind'] as String,
        restMethod: r['rest_method'] as String?,
        restPath: r['rest_path'] as String?,
        resourceId: r['resource_id'] as String,
        payload: (r['payload'] as List<int>),
        status: OpStatus.fromWire(r['status'] as String),
        attempts: r['attempts'] as int,
        nextRetryAt: r['next_retry_at'] as int,
        dispatchedAt: r['dispatched_at'] as int?,
        lastError: r['last_error'] as String?,
        acknowledgedAt: r['acknowledged_at'] as int?,
        createdAt: r['created_at'] as int,
        targetMessageId: r['target_message_id'] as String?,
        targetChannelId: r['target_channel_id'] as String?,
        sealedPayload: r['sealed_payload'] as List<int>?,
        peer: r['peer'] as String?,
        retryOf: r['retry_of'] as String?,
      );
}
