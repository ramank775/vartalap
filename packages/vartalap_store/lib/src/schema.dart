/// v3.0 SQLite schema — SPIKE_A_SCHEMA.md §2–§11.
///
/// Projections are authoritative. `outbound_ops` holds unsynced local
/// actions only. `op_id_seen` is recipient-side inbound dedup.
library vartalap_store.schema;

const int schemaVersion = 15;

const List<String> pragmas = [
  // A background engine (push wake, send job) holds its own connection to
  // the same file: wait for its lock instead of failing "database is locked".
  'PRAGMA busy_timeout = 5000',
  'PRAGMA journal_mode = WAL',
  // Decision 306: every commit reaches the disk. NORMAL could lose the
  // newest commits to a power cut (a sent message, the crypto state with
  // it); FULL costs one fsync per transaction.
  'PRAGMA synchronous = FULL',
  'PRAGMA wal_autocheckpoint = 1000',
  'PRAGMA foreign_keys = ON',
];

const List<String> ddl = [
  // §3 channels
  '''
  CREATE TABLE IF NOT EXISTS channels (
    channel_id              TEXT PRIMARY KEY,
    kind                    TEXT NOT NULL,
    name                    TEXT,
    avatar_url              TEXT,
    owner_user_id           TEXT NOT NULL,
    created_at              INTEGER NOT NULL,
    last_activity_ms        INTEGER NOT NULL,
    last_message_id         TEXT,
    unread_count            INTEGER NOT NULL DEFAULT 0,
    last_read_message_id    TEXT,
    tombstoned              INTEGER NOT NULL DEFAULT 0,

    -- Local-only chat metadata (V3_ARCHITECTURE decision 3 offline
    -- matrix: archive / mute / pin never leave the device). Kept as
    -- columns on `channels` rather than a `channel_settings` side
    -- table — one row per channel either way, and the chat-list query
    -- reads them without a join.
    pinned                  INTEGER NOT NULL DEFAULT 0,
    muted_until_ms          INTEGER,

    -- "Delete chat" tombstone. Local-only and distinct from
    -- `tombstoned` (a server-side ChannelDeleted): membership and the
    -- Groups listing are untouched, and the next message clears it.
    deleted_locally         INTEGER NOT NULL DEFAULT 0,

    -- Decision 305: the newest server time of our own messages deleted
    -- here (Delete for me). Recovering lost own messages never asks for
    -- one at or before it, so a deleted message never comes back.
    local_cut_ms            INTEGER
  )
  ''',
  '''
  CREATE INDEX IF NOT EXISTS idx_channels_last_activity
    ON channels(last_activity_ms DESC)
    WHERE tombstoned = 0
  ''',

  // §4 channel_members
  '''
  CREATE TABLE IF NOT EXISTS channel_members (
    channel_id   TEXT NOT NULL REFERENCES channels(channel_id) ON DELETE CASCADE,
    user_id      TEXT NOT NULL,
    role         TEXT NOT NULL,
    joined_at    INTEGER NOT NULL,
    removed_at   INTEGER,
    delivered_up_to INTEGER,
    read_up_to   INTEGER,
    PRIMARY KEY (channel_id, user_id)
  )
  ''',
  '''
  CREATE INDEX IF NOT EXISTS idx_channel_members_active
    ON channel_members(channel_id)
    WHERE removed_at IS NULL
  ''',
  '''
  CREATE INDEX IF NOT EXISTS idx_channel_members_user
    ON channel_members(user_id, channel_id)
    WHERE removed_at IS NULL
  ''',

  // §5 messages
  '''
  CREATE TABLE IF NOT EXISTS messages (
    message_id              TEXT PRIMARY KEY,
    channel_id              TEXT NOT NULL REFERENCES channels(channel_id) ON DELETE CASCADE,
    author_user_id          TEXT NOT NULL,

    body                    TEXT,
    content_type            TEXT,
    reply_to_message_id     TEXT,
    attachments             BLOB,
    forward_source          BLOB,

    client_timestamp_ms     INTEGER NOT NULL,
    -- SYNC_PROTOCOL §6: the channel is ordered by (server_timestamp_ms,
    -- message_id). NULL until our own op is ACKed.
    server_timestamp_ms     INTEGER,

    message_state           TEXT NOT NULL,
    state_updated_at        INTEGER NOT NULL,

    is_edited               INTEGER NOT NULL DEFAULT 0,
    last_edit_ms            INTEGER,

    tombstoned              INTEGER NOT NULL DEFAULT 0,
    tombstone_pending_until INTEGER,

    -- Pre-edit body, snapshotted while a MESSAGE_UPDATE op is in
    -- flight so a permanent reject can restore it (V3_ARCHITECTURE
    -- decision 11). Cleared on ACK.
    rollback_body           TEXT,

    -- Starred messages: when the user starred it, NULL when not.
    -- Local-only, like pin and mute; never leaves the device.
    starred_at              INTEGER,

    -- Decision 222: a timed message goes from this phone timer_sec
    -- after its server_timestamp_ms. NULL: not timed.
    timer_sec               INTEGER,

    -- Decision 222: a secure message's sealed secret, a ChatPayload
    -- holding only secure_box and secure_key (as `attachments` holds only
    -- its own field). NULL for any other message.
    secure                  BLOB,

    -- SYNC_PROTOCOL §27: a link preview, a ChatLinkPreview protobuf the
    -- sender's phone fetched. NULL when the message has none.
    link_preview            BLOB
  )
  ''',
  '''
  CREATE INDEX IF NOT EXISTS idx_messages_channel_order
    ON messages(channel_id, COALESCE(server_timestamp_ms, 9223372036854775807) DESC,
                (CASE WHEN server_timestamp_ms IS NULL THEN client_timestamp_ms END) DESC,
                message_id DESC)
  ''',
  '''
  CREATE INDEX IF NOT EXISTS idx_messages_author
    ON messages(author_user_id, message_id)
  ''',
  '''
  CREATE INDEX IF NOT EXISTS idx_messages_tombstone_pending
    ON messages(tombstone_pending_until)
    WHERE tombstone_pending_until IS NOT NULL
  ''',
  '''
  CREATE INDEX IF NOT EXISTS idx_messages_timed
    ON messages(server_timestamp_ms)
    WHERE timer_sec IS NOT NULL
  ''',
  '''
  CREATE INDEX IF NOT EXISTS idx_messages_starred
    ON messages(starred_at DESC)
    WHERE starred_at IS NOT NULL
  ''',

  // §6 reactions
  '''
  CREATE TABLE IF NOT EXISTS reactions (
    message_id  TEXT NOT NULL REFERENCES messages(message_id) ON DELETE CASCADE,
    user_id     TEXT NOT NULL,
    emoji       TEXT NOT NULL,
    added_at    INTEGER NOT NULL,
    PRIMARY KEY (message_id, user_id, emoji)
  )
  ''',
  '''
  CREATE INDEX IF NOT EXISTS idx_reactions_message ON reactions(message_id)
  ''',

  // §7 contacts
  '''
  CREATE TABLE IF NOT EXISTS contacts (
    user_id             TEXT PRIMARY KEY,
    username            TEXT,
    display_name        TEXT,
    avatar_url          TEXT,
    status_text         TEXT,
    phone_hash          TEXT,
    contact_book_name   TEXT,
    last_refreshed_ms   INTEGER NOT NULL
  )
  ''',
  '''
  CREATE INDEX IF NOT EXISTS idx_contacts_phone_hash
    ON contacts(phone_hash)
    WHERE phone_hash IS NOT NULL
  ''',
  '''
  CREATE INDEX IF NOT EXISTS idx_contacts_username
    ON contacts(username)
    WHERE username IS NOT NULL
  ''',

  // §8 outbound_ops
  '''
  CREATE TABLE IF NOT EXISTS outbound_ops (
    op_id              TEXT PRIMARY KEY,
    transport          TEXT NOT NULL,
    kind               TEXT NOT NULL,
    rest_method        TEXT,
    rest_path          TEXT,
    resource_id        TEXT NOT NULL,
    payload            BLOB NOT NULL,
    status             TEXT NOT NULL,
    attempts           INTEGER NOT NULL DEFAULT 0,
    next_retry_at      INTEGER NOT NULL,
    dispatched_at      INTEGER,
    last_error         TEXT,
    acknowledged_at    INTEGER,
    created_at         INTEGER NOT NULL,
    target_message_id  TEXT,
    target_channel_id  TEXT,
    sealed_payload     BLOB,
    peer               TEXT,
    retry_of           TEXT
  )
  ''',
  '''
  CREATE INDEX IF NOT EXISTS idx_outbound_ops_pending
    ON outbound_ops(next_retry_at)
    WHERE status IN ('pending', 'retrying')
  ''',
  '''
  CREATE INDEX IF NOT EXISTS idx_outbound_ops_inflight
    ON outbound_ops(dispatched_at)
    WHERE status = 'in_flight'
  ''',
  '''
  CREATE INDEX IF NOT EXISTS idx_outbound_ops_resource
    ON outbound_ops(resource_id)
  ''',
  '''
  CREATE INDEX IF NOT EXISTS idx_outbound_ops_target_message
    ON outbound_ops(target_message_id)
    WHERE target_message_id IS NOT NULL
  ''',

  // SYNC_PROTOCOL §6b — inbound ops that target a message we don't
  // hold yet (an edit, delete or reaction that beat its create here).
  // Applied, in server order, the moment the message lands; bounded by
  // ChatStore. Columns are the decoded op, since the store doesn't
  // parse ChatPayload.
  '''
  CREATE TABLE IF NOT EXISTS pending_ops (
    op_id                TEXT PRIMARY KEY,
    channel_id           TEXT NOT NULL REFERENCES channels(channel_id) ON DELETE CASCADE,
    target_message_id    TEXT NOT NULL,
    kind                 TEXT NOT NULL,
    sender_user_id       TEXT NOT NULL,
    server_timestamp_ms  INTEGER NOT NULL,
    body                 TEXT,
    content_type         TEXT,
    attachments          BLOB,
    emoji                TEXT,
    received_at          INTEGER NOT NULL
  )
  ''',
  '''
  CREATE INDEX IF NOT EXISTS idx_pending_ops_target
    ON pending_ops(target_message_id)
  ''',

  // §9 op_id_seen
  '''
  CREATE TABLE IF NOT EXISTS op_id_seen (
    channel_id  TEXT NOT NULL REFERENCES channels(channel_id) ON DELETE CASCADE,
    op_id       TEXT NOT NULL,
    seen_at     INTEGER NOT NULL,
    PRIMARY KEY (channel_id, op_id)
  )
  ''',
  '''
  CREATE INDEX IF NOT EXISTS idx_op_id_seen_age
    ON op_id_seen(channel_id, seen_at)
  ''',

  // SYNC_PROTOCOL §10.6 — the pull pointer: the newest
  // server_timestamp_ms among the pushes this account has handled, the
  // next pull's `since`. One row; none reads as 0. v3 adds it through
  // [ddl] alone, which onUpgrade re-runs.
  '''
  CREATE TABLE IF NOT EXISTS sync_state (
    id                INTEGER PRIMARY KEY CHECK (id = 1),
    newest_handled_ms INTEGER NOT NULL
  )
  ''',

  // Decision 222 — the earlier versions of an edited message, kept on
  // this phone only from the edits it already sends and receives: each
  // body and when it was written. [op_id] is our own edit that replaced
  // it, so a rejected edit can take its rows back. v8 adds it through
  // [ddl].
  '''
  CREATE TABLE IF NOT EXISTS message_versions (
    message_id  TEXT NOT NULL REFERENCES messages(message_id) ON DELETE CASCADE,
    body        TEXT,
    made_at_ms  INTEGER NOT NULL,
    op_id       TEXT
  )
  ''',
  '''
  CREATE INDEX IF NOT EXISTS idx_message_versions
    ON message_versions(message_id)
  ''',

  // AUTH_CONTRACT §7.4 (decision 208) — address-book numbers a lookup
  // found no account for, and when, so each is asked about again only
  // after its cooling period. v7 adds it through [ddl].
  '''
  CREATE TABLE IF NOT EXISTS phone_lookup_misses (
    phone_hash TEXT PRIMARY KEY,
    checked_ms INTEGER NOT NULL
  )
  ''',

  // Decision 223 — labels the user tags contacts with. Private: they
  // never leave the phone; a timeline post's audience is resolved from
  // them here. v9 adds these through [ddl]; [seedLabels] fills in the
  // defaults once.
  '''
  CREATE TABLE IF NOT EXISTS labels (
    label_id  INTEGER PRIMARY KEY AUTOINCREMENT,
    name      TEXT NOT NULL
  )
  ''',
  '''
  CREATE TABLE IF NOT EXISTS label_members (
    label_id  INTEGER NOT NULL REFERENCES labels(label_id) ON DELETE CASCADE,
    user_id   TEXT NOT NULL,
    PRIMARY KEY (label_id, user_id)
  )
  ''',

  // Decisions 219-221 — invite-only. The server's word, mirrored: the
  // pending invites this phone can see (`channel_id` a group's id or the
  // pair's DM id), and per person whether we are connected and whether
  // we blocked them. v10 adds both through [ddl].
  '''
  CREATE TABLE IF NOT EXISTS invites (
    channel_id  TEXT NOT NULL,
    to_user     TEXT NOT NULL,
    from_user   TEXT NOT NULL,
    name        TEXT,
    created_at  INTEGER NOT NULL,
    PRIMARY KEY (channel_id, to_user)
  )
  ''',
  '''
  CREATE TABLE IF NOT EXISTS connections (
    user_id    TEXT PRIMARY KEY,
    connected  INTEGER NOT NULL DEFAULT 0,
    blocked    INTEGER NOT NULL DEFAULT 0
  )
  ''',

  // Message info (SYNC_PROTOCOL §25.2): each receipt that moved a member's
  // marker on, and when the server took it, so own messages can say when
  // each member got and read them. `read` 0: delivered. v12 adds it
  // through [ddl]; markers older than it have no time.
  '''
  CREATE TABLE IF NOT EXISTS receipt_marks (
    channel_id  TEXT NOT NULL REFERENCES channels(channel_id) ON DELETE CASCADE,
    user_id     TEXT NOT NULL,
    read        INTEGER NOT NULL,
    up_to       INTEGER NOT NULL,
    at_ms       INTEGER NOT NULL
  )
  ''',
  '''
  CREATE INDEX IF NOT EXISTS idx_receipt_marks
    ON receipt_marks(channel_id, user_id, up_to)
  ''',

  // Decision 134 — answers to an event message (SYNC_PROTOCOL §25.3):
  // each person's newest, by server time. v13 adds it through [ddl].
  '''
  CREATE TABLE IF NOT EXISTS event_rsvps (
    message_id  TEXT NOT NULL REFERENCES messages(message_id) ON DELETE CASCADE,
    user_id     TEXT NOT NULL,
    going       INTEGER NOT NULL,
    at_ms       INTEGER NOT NULL,
    PRIMARY KEY (message_id, user_id)
  )
  ''',
];

/// Decision 223: the labels a new database, or one upgraded to v9,
/// starts with. Once only: the user may rename or delete them.
const List<String> seedLabels = [
  "INSERT INTO labels (name) VALUES ('Family'), ('Friends'), ('Close')",
];

/// v1 → v2: the server stopped sequencing (SYNC_PROTOCOL §6), so the
/// client-assigned `resource_seq` and the server-stamped
/// `delivery_sequence` go, and so does the never-used `snapshots`
/// table. Run before [ddl], which then creates the new indexes.
const List<String> migrateV1ToV2 = [
  'DROP TABLE IF EXISTS resource_seq',
  'DROP TABLE IF EXISTS snapshots',
  'DROP INDEX IF EXISTS idx_outbound_ops_resource',
  'ALTER TABLE outbound_ops DROP COLUMN resource_seq',
  'DROP INDEX IF EXISTS idx_messages_channel_order',
  'DROP INDEX IF EXISTS idx_messages_channel_latest',
  'ALTER TABLE messages DROP COLUMN delivery_sequence',
];

/// v3 → v4: `messages.starred_at` (Starred messages). Run before [ddl],
/// which then creates its index.
const List<String> migrateV3ToV4 = [
  'ALTER TABLE messages ADD COLUMN starred_at INTEGER',
];

/// v4 → v5 (decision 188): `outbound_ops.sealed_payload`, the encrypted
/// bytes of a WS op, kept so a retry resends the same ciphertext; `peer`
/// and `retry_of` for re-sends to a phone that could not decrypt one.
const List<String> migrateV4ToV5 = [
  'ALTER TABLE outbound_ops ADD COLUMN sealed_payload BLOB',
  'ALTER TABLE outbound_ops ADD COLUMN peer TEXT',
  'ALTER TABLE outbound_ops ADD COLUMN retry_of TEXT',
];

/// v5 → v6 (decision 202): each member's receipt markers, so a group
/// message turns delivered or read only once every member it went to has.
const List<String> migrateV5ToV6 = [
  'ALTER TABLE channel_members ADD COLUMN delivered_up_to INTEGER',
  'ALTER TABLE channel_members ADD COLUMN read_up_to INTEGER',
];

/// v9 → v10 (decision 222): `messages.timer_sec`, timed messages. Run
/// before [ddl], which then creates its index.
const List<String> migrateV9ToV10 = [
  'ALTER TABLE messages ADD COLUMN timer_sec INTEGER',
];

/// v10 → v11 (decision 222): `messages.secure`, secure messages.
const List<String> migrateV10ToV11 = [
  'ALTER TABLE messages ADD COLUMN secure BLOB',
];

/// v13 → v14 (SYNC_PROTOCOL §27): `messages.link_preview`.
const List<String> migrateV13ToV14 = [
  'ALTER TABLE messages ADD COLUMN link_preview BLOB',
];

/// v14 → v15 (SYNC_PROTOCOL §28): `channels.local_cut_ms`.
const List<String> migrateV14ToV15 = [
  'ALTER TABLE channels ADD COLUMN local_cut_ms INTEGER',
];
