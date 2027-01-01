//! Messages and what is done to them: edits, deletes, reactions, answers to an
//! event, receipts. The inbound writers of the Dart `ChatStore`.

use courier::rusqlite::{params, Connection, OptionalExtension};

use courier::made_ms;
use courier::Result;

/// Stands for a message this phone could not decrypt, until its re-send.
pub const UNDECRYPTED: &str = "application/x-vartalap-undecrypted";
/// A timed message whose time is up (decision 222).
const EXPIRED: &str = "application/x-vartalap-expired";
pub const GROUP_EVENT: &str = "application/x-vartalap-group-event";
const EVENT: &str = "text/calendar";

/// "Delete for everyone" (decision 222): five minutes, and one of grace.
const DELETE_WINDOW_MS: i64 = 6 * 60 * 1000;
/// How long, and how many, early ops wait for their message.
const PARKED_MS: i64 = 30 * 24 * 60 * 60 * 1000;

/// A channel's order, newest first (SYNC_PROTOCOL §6): `idx_messages_channel_order`
/// is built on exactly these terms.
macro_rules! newest_first {
    () => {
        "COALESCE(server_timestamp_ms, 9223372036854775807) DESC,
         CASE WHEN server_timestamp_ms IS NULL THEN client_timestamp_ms END DESC,
         message_id DESC"
    };
}

#[derive(Default)]
pub struct Message<'a> {
    pub id: &'a str,
    pub channel: &'a str,
    pub author: &'a str,
    pub body: Option<&'a str>,
    pub content_type: Option<&'a str>,
    pub reply_to: Option<&'a str>,
    pub attachments: Option<Vec<u8>>,
    pub forward_source: Option<Vec<u8>>,
    pub client_ms: i64,
    pub server_ms: i64,
    pub timer_sec: Option<u32>,
    pub secure: Option<Vec<u8>>,
    pub link_preview: Option<Vec<u8>>,
}

/// An op on a message there may not be yet; a row of `pending_ops`.
#[derive(Default)]
pub struct Targeted {
    pub op_id: String,
    pub channel: String,
    pub message: String,
    pub kind: String,
    pub sender: String,
    pub server_ms: i64,
    pub body: Option<String>,
    pub content_type: Option<String>,
    pub attachments: Option<Vec<u8>>,
    pub emoji: Option<String>,
    /// When a delete was made, if not when its op id was: a re-send stands for
    /// the op it re-sends.
    pub made_ms: Option<i64>,
}

/// Points the chat list at the newest message of the channel [message] is in:
/// arrival order is not channel order.
pub fn refresh_last(db: &Connection, message: &str) -> Result<()> {
    db.prepare_cached(concat!(
        "UPDATE channels
            SET last_message_id = (SELECT message_id FROM messages
                                    WHERE channel_id = channels.channel_id
                                    ORDER BY ",
        newest_first!(),
        " LIMIT 1)
          WHERE channel_id = (SELECT channel_id FROM messages WHERE message_id = ?)"
    ))?
    .execute([message])?;
    Ok(())
}

/// Stores [m], raises its chat, and applies what came for it before it did
/// (§6b). One we hold already changes nothing: the same message can come under
/// two op ids.
pub fn insert(db: &Connection, me: &str, m: &Message, now: i64) -> Result<()> {
    // a timed message whose time was up before it got here shows only its place
    // and never counts as unread
    let expired = m
        .timer_sec
        .is_some_and(|sec| m.server_ms + i64::from(sec) * 1000 <= now);
    let keep = !expired;
    let inserted = db
        .prepare_cached(
            "INSERT OR IGNORE INTO messages
               (message_id, channel_id, author_user_id, body, content_type,
                reply_to_message_id, attachments, forward_source,
                client_timestamp_ms, server_timestamp_ms, message_state,
                state_updated_at, tombstoned, timer_sec, secure, link_preview)
             VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'sent', ?, ?, ?, ?, ?)",
        )?
        .execute(params![
            m.id,
            m.channel,
            m.author,
            m.body.filter(|_| keep),
            if expired {
                Some(EXPIRED)
            } else {
                m.content_type
            },
            m.reply_to,
            m.attachments.as_ref().filter(|_| keep),
            m.forward_source.as_ref().filter(|_| keep),
            m.client_ms,
            m.server_ms,
            now,
            expired,
            m.timer_sec,
            m.secure.as_ref().filter(|_| keep),
            m.link_preview.as_ref().filter(|_| keep),
        ])?;
    if inserted == 0 {
        return Ok(());
    }
    // MAX: an older message that comes late must not push the chat down
    db.prepare_cached(
        "UPDATE channels
            SET last_activity_ms = MAX(last_activity_ms, ?),
                unread_count = unread_count + ?, deleted_locally = 0
          WHERE channel_id = ?",
    )?
    .execute(params![m.server_ms, m.author != me && keep, m.channel])?;
    refresh_last(db, m.id)?;
    for op in parked(db, m.id)? {
        apply_or_park(db, &op, now)?;
    }
    db.prepare_cached("DELETE FROM pending_ops WHERE target_message_id = ?")?
        .execute([m.id])?;
    Ok(())
}

/// The ops waiting for [message], in the server's order.
fn parked(db: &Connection, message: &str) -> Result<Vec<Targeted>> {
    let mut query = db.prepare_cached(
        "SELECT op_id, channel_id, kind, sender_user_id, server_timestamp_ms,
                body, content_type, attachments, emoji
           FROM pending_ops WHERE target_message_id = ?
          ORDER BY server_timestamp_ms, op_id",
    )?;
    let ops = query.query_map([message], |row| {
        Ok(Targeted {
            op_id: row.get(0)?,
            channel: row.get(1)?,
            message: message.into(),
            kind: row.get(2)?,
            sender: row.get(3)?,
            server_ms: row.get(4)?,
            body: row.get(5)?,
            content_type: row.get(6)?,
            attachments: row.get(7)?,
            emoji: row.get(8)?,
            made_ms: None,
        })
    })?;
    Ok(ops.collect::<courier::rusqlite::Result<_>>()?)
}

/// Applies [op] if its sender may (§6a.4), or keeps it until its message is
/// here (§6b): who wrote that is checked then. An op that may not is dropped
/// without a trace.
pub fn apply_or_park(db: &Connection, op: &Targeted, now: i64) -> Result<()> {
    let target = db
        .prepare_cached(
            "SELECT author_user_id, tombstoned, server_timestamp_ms, last_edit_ms,
                    timer_sec, content_type
               FROM messages WHERE message_id = ?",
        )?
        .query_row([&op.message], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, bool>(1)?,
                row.get::<_, Option<i64>>(2)?,
                row.get::<_, Option<i64>>(3)?,
                row.get::<_, Option<i64>>(4)?,
                row.get::<_, Option<String>>(5)?,
            ))
        })
        .optional()?;
    let Some((author, tombstoned, sent_ms, last_edit_ms, timer_sec, content_type)) = target else {
        return park(db, op, now);
    };
    let by_author = author == op.sender;
    // a timed message whose time is up takes nothing more
    if let (Some(timer), Some(sent)) = (timer_sec, sent_ms) {
        if sent + timer * 1000 <= now {
            return Ok(());
        }
    }
    match op.kind.as_str() {
        "update" if !tombstoned && by_author => {
            if last_edit_ms.is_some_and(|last| op.server_ms < last) {
                // an older edit after a newer one: history only
                db.prepare_cached(
                    "INSERT INTO message_versions (message_id, body, made_at_ms) VALUES (?, ?, ?)",
                )?
                .execute(params![op.message, op.body, op.server_ms])?;
                return Ok(());
            }
            // the text it replaces stays as an earlier version (decision 222)
            db.prepare_cached(
                "INSERT INTO message_versions (message_id, body, made_at_ms)
                 SELECT message_id, body,
                        COALESCE(last_edit_ms, server_timestamp_ms, client_timestamp_ms)
                   FROM messages WHERE message_id = ?",
            )?
            .execute([&op.message])?;
            db.prepare_cached(
                "UPDATE messages SET body = ?, content_type = ?, attachments = ?,
                        is_edited = 1, last_edit_ms = ?, state_updated_at = ?
                  WHERE message_id = ?",
            )?
            .execute(params![
                op.body,
                op.content_type,
                op.attachments,
                op.server_ms,
                now,
                op.message
            ])?;
        }
        "delete" if by_author => {
            let made = op.made_ms.or_else(|| made_ms(&op.op_id));
            if let (Some(made), Some(sent)) = (made, sent_ms) {
                if made - sent > DELETE_WINDOW_MS {
                    return Ok(());
                }
            }
            db.prepare_cached(
                "UPDATE messages SET tombstoned = 1, body = NULL, content_type = NULL,
                        attachments = NULL, secure = NULL, link_preview = NULL,
                        state_updated_at = ?
                  WHERE message_id = ?",
            )?
            .execute(params![now, op.message])?;
            db.prepare_cached("DELETE FROM message_versions WHERE message_id = ?")?
                .execute([&op.message])?;
        }
        "reaction_add" if !tombstoned => {
            db.prepare_cached(
                "INSERT OR IGNORE INTO reactions (message_id, user_id, emoji, added_at)
                 VALUES (?, ?, ?, ?)",
            )?
            .execute(params![op.message, op.sender, op.emoji, now])?;
        }
        "reaction_remove" => {
            db.prepare_cached(
                "DELETE FROM reactions WHERE message_id = ? AND user_id = ? AND emoji = ?",
            )?
            .execute(params![op.message, op.sender, op.emoji])?;
        }
        "rsvp" if !tombstoned && content_type.as_deref() == Some(EVENT) => {
            db.prepare_cached(
                "INSERT INTO event_rsvps (message_id, user_id, going, at_ms) VALUES (?, ?, ?, ?)
                 ON CONFLICT (message_id, user_id) DO UPDATE
                    SET going = excluded.going, at_ms = excluded.at_ms
                  WHERE excluded.at_ms >= event_rsvps.at_ms",
            )?
            .execute(params![
                op.message,
                op.sender,
                op.emoji.as_deref() == Some("going"),
                op.server_ms
            ])?;
        }
        _ => {}
    }
    Ok(())
}

/// ponytail: at most 30 days and 1,000 of them. A parked delete is judged by
/// its own op id's time; one re-sent that also beat its message loses the
/// original's.
fn park(db: &Connection, op: &Targeted, now: i64) -> Result<()> {
    // in a channel we do not hold there is nothing to wait for
    let parked = db
        .prepare_cached(
            "INSERT OR IGNORE INTO pending_ops
               (op_id, channel_id, target_message_id, kind, sender_user_id,
                server_timestamp_ms, body, content_type, attachments, emoji, received_at)
             SELECT ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11
              WHERE EXISTS (SELECT 1 FROM channels WHERE channel_id = ?2)",
        )?
        .execute(params![
            op.op_id,
            op.channel,
            op.message,
            op.kind,
            op.sender,
            op.server_ms,
            op.body,
            op.content_type,
            op.attachments,
            op.emoji,
            now
        ])?;
    if parked > 0 {
        db.prepare_cached("DELETE FROM pending_ops WHERE received_at < ?")?
            .execute([now - PARKED_MS])?;
        db.prepare_cached(
            "DELETE FROM pending_ops WHERE op_id NOT IN
               (SELECT op_id FROM pending_ops ORDER BY received_at DESC LIMIT 1000)",
        )?
        .execute([])?;
    }
    Ok(())
}

/// Takes away the place held for a message its re-send now brings, and says
/// what server time it had. It counted as unread; the re-send counts again.
pub fn remove_placeholder(db: &Connection, message: &str) -> Result<Option<i64>> {
    let gone = db
        .prepare_cached(
            "DELETE FROM messages WHERE message_id = ? RETURNING channel_id, server_timestamp_ms",
        )?
        .query_row([message], |row| Ok((row.get::<_, String>(0)?, row.get(1)?)))
        .optional()?;
    let Some((channel, server_ms)) = gone else {
        return Ok(None);
    };
    db.prepare_cached(concat!(
        "UPDATE channels
            SET unread_count = MAX(unread_count - 1, 0),
                last_message_id = (SELECT message_id FROM messages
                                    WHERE channel_id = channels.channel_id
                                    ORDER BY ",
        newest_first!(),
        " LIMIT 1)
          WHERE channel_id = ?"
    ))?
    .execute([channel])?;
    Ok(server_ms)
}

#[derive(Clone, Copy, PartialEq)]
pub enum State {
    Delivered,
    Read,
    Rejected,
}

impl State {
    fn name(self) -> &'static str {
        match self {
            State::Delivered => "delivered",
            State::Read => "read",
            State::Rejected => "rejected",
        }
    }

    /// The states before it: a message never goes back.
    fn earlier(self) -> &'static str {
        match self {
            State::Delivered => "'pending', 'sending', 'sent'",
            State::Read => "'pending', 'sending', 'sent', 'delivered'",
            State::Rejected => "'pending', 'sending', 'sent', 'delivered', 'read'",
        }
    }
}

pub fn set_state(db: &Connection, message: &str, state: State, at_ms: i64) -> Result<()> {
    db.prepare_cached(&format!(
        "UPDATE messages SET message_state = ?, state_updated_at = ?
          WHERE message_id = ? AND message_state IN ({})",
        state.earlier()
    ))?
    .execute(params![state.name(), at_ms, message])?;
    Ok(())
}

/// [from] has everything in [channel] up to the server time [marker], and has
/// read it if [state] says so. Our messages there turn over once everyone they
/// went to is past them (decision 202).
pub fn receipt(
    db: &Connection,
    me: &str,
    channel: &str,
    from: &str,
    state: State,
    marker: i64,
    at_ms: i64,
) -> Result<()> {
    let read = state == State::Read;
    let up_to = if read {
        "read_up_to"
    } else {
        "delivered_up_to"
    };
    // a read is also a delivery
    db.prepare_cached(
        "UPDATE channel_members
            SET delivered_up_to = MAX(COALESCE(delivered_up_to, 0), ?1),
                read_up_to = CASE WHEN ?2 THEN MAX(COALESCE(read_up_to, 0), ?1)
                                  ELSE read_up_to END
          WHERE channel_id = ?3 AND user_id = ?4",
    )?
    .execute(params![marker, read, channel, from])?;
    // Message info (§25.2): when they got there, unless an earlier receipt
    // covered as much
    db.prepare_cached(
        "INSERT INTO receipt_marks (channel_id, user_id, read, up_to, at_ms)
         SELECT ?1, ?2, ?3, ?4, ?5
          WHERE EXISTS (SELECT 1 FROM channels WHERE channel_id = ?1)
            AND NOT EXISTS (SELECT 1 FROM receipt_marks
                             WHERE channel_id = ?1 AND user_id = ?2 AND read >= ?3
                               AND up_to >= ?4 AND at_ms <= ?5)",
    )?
    .execute(params![channel, from, read, marker, at_ms])?;
    db.prepare_cached(&format!(
        "UPDATE messages AS m SET message_state = ?1, state_updated_at = ?2
          WHERE channel_id = ?3 AND author_user_id = ?4 AND server_timestamp_ms <= ?5
            AND message_state IN ({})
            AND NOT EXISTS (
              SELECT 1 FROM channel_members cm
               WHERE cm.channel_id = m.channel_id AND cm.user_id != ?4
                 AND cm.removed_at IS NULL
                 AND cm.joined_at <= m.server_timestamp_ms
                 AND COALESCE(cm.{up_to}, 0) < m.server_timestamp_ms)",
        state.earlier()
    ))?
    .execute(params![state.name(), at_ms, channel, me, marker])?;
    Ok(())
}

/// The server time of the newest message in [channel] from someone else: what a
/// receipt of ours is up to.
pub fn latest_from_others(db: &Connection, me: &str, channel: &str) -> Result<Option<i64>> {
    let latest = db
        .prepare_cached(concat!(
            "SELECT COALESCE(server_timestamp_ms, 0) FROM messages
              WHERE channel_id = ? AND tombstoned = 0 AND author_user_id != ?
                AND content_type IS NOT 'application/x-vartalap-group-event'
                AND message_state != 'imported'
              ORDER BY ",
            newest_first!(),
            " LIMIT 1"
        ))?
        .query_row([channel, me], |row| row.get(0))
        .optional()?;
    Ok(latest)
}

/// §28, decision 305: a receipt covers a message of ours at [marker] that this
/// phone does not hold, though it holds older ones: a power cut took its newest.
/// The time after which to ask for them; none if nothing is missing.
pub fn lost_since(db: &Connection, me: &str, channel: &str, marker: i64) -> Result<Option<i64>> {
    // another app's export is not of this chat (decision 342)
    let (cut, held, newest): (Option<i64>, bool, Option<i64>) = db
        .prepare_cached(
            "SELECT (SELECT local_cut_ms FROM channels WHERE channel_id = ?1),
                    EXISTS (SELECT 1 FROM messages WHERE channel_id = ?1
                               AND server_timestamp_ms = ?3 AND message_state != 'imported'),
                    (SELECT MAX(server_timestamp_ms) FROM messages
                      WHERE channel_id = ?1 AND author_user_id = ?2
                        AND server_timestamp_ms <= ?3 AND message_state != 'imported')",
        )?
        .query_row(params![channel, me, marker], |row| {
            Ok((row.get(0)?, row.get(1)?, row.get(2)?))
        })?;
    // what we deleted here must stay gone
    let since = newest.map(|newest| newest.max(cut.unwrap_or(0)));
    Ok(since.filter(|since| !held && *since < marker))
}
