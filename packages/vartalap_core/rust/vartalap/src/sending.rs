//! What a phone tells for what it received, and how an op of a chat goes out.

use courier::rusqlite::{params, Connection, OptionalExtension, TransactionBehavior};
use courier::{dm_channel, is_dm, queue, Marks, Op, Result};
use prost::Message;
use uuid::Uuid;

use crate::messages::{self, latest_from_others};
use crate::proto::{ChatPayload, ChatPayloadType as Type};

/// Whether something from someone else in [channel] can be read here and its
/// author was not told so.
pub fn owes_receipt(db: &Connection, me: &str, channel: &str) -> Result<bool> {
    Ok(db
        .prepare_cached(
            "SELECT 1 FROM messages
              WHERE channel_id = ? AND author_user_id != ? AND message_state = 'sent'
                AND tombstoned = 0
                AND COALESCE(content_type, '') NOT IN (
                  'application/x-vartalap-group-event', 'application/x-vartalap-undecrypted')",
        )?
        .exists([channel, me])?)
}

/// Queues the receipt for everything in [channel] from others that has none
/// of its kind yet: `delivered`, or [read], which is both. A group's goes
/// over 1:1 to each author it is for (decision 218). The ops queued, and
/// the server time they are up to.
///
/// The state of a message from someone else is the receipt it got.
pub fn queue_receipts(
    db: &mut Connection,
    me: &str,
    read_receipts: bool,
    channel: &str,
    read: bool,
    now: i64,
) -> Result<(Vec<String>, i64)> {
    let dm = is_dm(channel);
    // decision 223: with read receipts off a DM is only told delivered
    let read = read && (read_receipts || !dm);
    let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let Some(marker) = latest_from_others(&tx, me, channel)? else {
        return Ok((vec![], 0));
    };
    let waiting = if read {
        "'sent', 'delivered'"
    } else {
        "'sent'"
    };
    // one statement: whom it is for, and that they have it now
    let mut authors: Vec<String> = tx
        .prepare_cached(&format!(
            "UPDATE messages SET message_state = ?
              WHERE channel_id = ? AND author_user_id != ? AND server_timestamp_ms <= ?
                AND message_state IN ({waiting}) AND tombstoned = 0
                AND content_type IS NOT 'application/x-vartalap-group-event'
             RETURNING author_user_id"
        ))?
        .query_map(
            params![if read { "read" } else { "delivered" }, channel, me, marker],
            |row| row.get(0),
        )?
        .collect::<courier::rusqlite::Result<_>>()?;
    authors.sort();
    authors.dedup();
    if dm {
        authors.truncate(1);
    }
    let group_id = if dm { vec![] } else { id_bytes(channel) };
    let kind = if read {
        Type::TypeReadReceipt
    } else {
        Type::TypeDeliveryReceipt
    };
    let payload = ChatPayload {
        version: 1,
        r#type: kind.into(),
        group_id,
        marker_server_timestamp_ms: marker as u64,
        ..Default::default()
    }
    .encode_to_vec();
    let mut ops = vec![];
    for author in &authors {
        let theirs = dm_channel(me, author);
        let op = Op {
            channel: if dm { channel } else { &theirs },
            peer: (!dm).then_some(author),
            payload: payload.clone(),
            kind: "chat_payload",
            retry_of: None,
        };
        ops.push(queue(&tx, me, op, now)?);
    }
    tx.commit()?;
    Ok((ops, marker))
}

/// An id as the wire has it.
pub fn id_bytes(id: &str) -> Vec<u8> {
    Uuid::parse_str(id).map_or(vec![], |id| id.as_bytes().to_vec())
}

// §12.1: an envelope's class, and whether it is silent
const SILENT: u32 = 1;
const MESSAGE: u32 = 0;
const MUTATION: u32 = 1 << 1 | SILENT;
const RECEIPT: u32 = 2 << 1 | SILENT;
const LOCATION: u32 = 7 << 1;

/// The Dart `frameClassOf`, `liveLocationWire` and `ttlSecOf`.
pub fn marks(kind: &str, payload: &[u8]) -> Marks {
    let marks = |flags, ttl_sec| Marks {
        flags,
        ttl_sec,
        fleeting: false,
    };
    if kind != "chat_payload" {
        return marks(MUTATION, 0);
    }
    let Ok(chat) = ChatPayload::decode(payload) else {
        return marks(MESSAGE, 0);
    };
    const MINUTE: u32 = 60;
    match chat.r#type() {
        Type::TypeReadReceipt | Type::TypeDeliveryReceipt => marks(RECEIPT, 0),
        Type::TypeMessageUpdate
        | Type::TypeMessageDelete
        | Type::TypeReactionAdd
        | Type::TypeReactionRemove => marks(MUTATION, 0),
        Type::TypeLiveLocationUpdate => Marks {
            fleeting: true,
            ..marks(LOCATION | SILENT, 15 * MINUTE)
        },
        Type::TypeLiveLocationStop => marks(LOCATION | SILENT, 8 * 60 * MINUTE),
        Type::TypeLiveLocationControl => marks(LOCATION, 60 * MINUTE),
        Type::TypeLiveLocationPermission => marks(LOCATION | SILENT, 0),
        Type::TypeMessageCreate => marks(MESSAGE, chat.timer_sec),
        _ => marks(MESSAGE, 0),
    }
}

/// The server has the op for [message] since [at]: the Dart `_handleSuccess`.
pub fn sent(db: &Connection, kind: &str, message: &str, at: i64, now: i64) -> Result<()> {
    match kind {
        "chat_payload" => {
            db.prepare_cached(
                "UPDATE messages
                    SET message_state = CASE WHEN message_state IN ('pending', 'sending')
                                             THEN 'sent' ELSE message_state END,
                        state_updated_at = ?, server_timestamp_ms = ?
                  WHERE message_id = ?",
            )?
            .execute(params![now, at, message])?;
            messages::refresh_last(db, message)?;
        }
        "message_edit" => {
            db.prepare_cached(
                "UPDATE messages SET rollback_body = NULL, last_edit_ms = ? WHERE message_id = ?",
            )?
            .execute(params![now, message])?;
        }
        "message_delete" => {
            db.prepare_cached(
                "UPDATE messages SET body = NULL, content_type = NULL, attachments = NULL,
                        secure = NULL, link_preview = NULL, rollback_body = NULL
                  WHERE message_id = ?",
            )?
            .execute([message])?;
            db.prepare_cached("DELETE FROM message_versions WHERE message_id = ?")?
                .execute([message])?;
        }
        _ => {}
    }
    Ok(())
}

/// The op of [kind] for [message] will never get there: the Dart
/// `_rollbackForTerminalOp`. A reaction stays, and the app says it failed.
pub fn undo(db: &Connection, op_id: &str, kind: &str, message: &str, now: i64) -> Result<()> {
    match kind {
        "chat_payload" => {
            db.prepare_cached(
                "UPDATE messages SET message_state = 'rejected', state_updated_at = ?
                  WHERE message_id = ?",
            )?
            .execute(params![now, message])?;
        }
        // the delete is undone: the message is back
        "message_delete" => {
            db.prepare_cached(
                "UPDATE messages
                    SET tombstoned = 0, tombstone_pending_until = NULL, state_updated_at = ?
                  WHERE message_id = ?",
            )?
            .execute(params![now, message])?;
        }
        "message_edit" => {
            // the versions this edit and any after it kept go with it; what is
            // left says whether the text before was an edit too, and its time
            let mark = db
                .prepare_cached("SELECT rowid, made_at_ms FROM message_versions WHERE op_id = ?")?
                .query_row([op_id], |row| {
                    Ok((row.get::<_, i64>(0)?, row.get::<_, Option<i64>>(1)?))
                })
                .optional()?;
            let Some((first, made_at)) = mark else {
                // queued by a build that kept no versions
                db.prepare_cached(
                    "UPDATE messages
                        SET body = COALESCE(rollback_body, body), rollback_body = NULL,
                            is_edited = last_edit_ms IS NOT NULL, state_updated_at = ?
                      WHERE message_id = ?",
                )?
                .execute(params![now, message])?;
                return Ok(());
            };
            db.prepare_cached("DELETE FROM message_versions WHERE message_id = ? AND rowid >= ?")?
                .execute(params![message, first])?;
            let edited = db
                .prepare_cached("SELECT 1 FROM message_versions WHERE message_id = ?")?
                .exists([message])?;
            db.prepare_cached(
                "UPDATE messages
                    SET body = COALESCE(rollback_body, body), rollback_body = NULL,
                        is_edited = ?, last_edit_ms = ?, state_updated_at = ?
                  WHERE message_id = ?",
            )?
            .execute(params![edited, made_at.filter(|_| edited), now, message])?;
        }
        _ => {}
    }
    Ok(())
}
