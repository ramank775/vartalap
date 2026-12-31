//! What this phone sends for what it received: receipts, and ops for an op.

use prost::Message;
use rusqlite::{params, Connection, TransactionBehavior};
use uuid::Uuid;

use crate::envelope::{dm_channel, is_dm, new_id};
use crate::messages::latest_from_others;
use crate::proto::payload::{ChatPayload, ChatPayloadType as Type};
use crate::{Result, Store};

/// An op for the queue the app sends from (`outbound_ops`).
pub struct Op<'a> {
    pub channel: &'a str,
    pub peer: Option<&'a str>,
    pub payload: Vec<u8>,
    pub kind: &'a str,
    pub retry_of: Option<&'a str>,
}

pub fn queue(db: &Connection, me: &str, op: Op, now: i64) -> Result<()> {
    db.prepare_cached(
        "INSERT INTO outbound_ops
           (op_id, transport, kind, resource_id, target_channel_id, peer, payload,
            retry_of, status, next_retry_at, created_at)
         VALUES (?1, 'ws', ?2, ?3, ?3, ?4, ?5, ?6, 'pending', ?7, ?7)",
    )?
    .execute(params![
        new_id(me, now),
        op.kind,
        op.channel,
        op.peer,
        op.payload,
        op.retry_of,
        now
    ])?;
    Ok(())
}

impl Store {
    /// Queues the receipt for everything in [channel] from others that has none
    /// of its kind yet: `delivered`, or [read], which is both. A group's goes
    /// over 1:1 to each author it is for (decision 218). How many were queued.
    ///
    /// The state of a message from someone else is the receipt it got.
    pub fn queue_receipts(&mut self, channel: &str, read: bool, now: i64) -> Result<usize> {
        let dm = is_dm(channel);
        // decision 223: with read receipts off a DM is only told delivered
        let read = read && (self.read_receipts || !dm);
        let tx = self
            .db
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let me = &self.me.user;
        let Some(marker) = latest_from_others(&tx, me, channel)? else {
            return Ok(0);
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
            .collect::<rusqlite::Result<_>>()?;
        authors.sort();
        authors.dedup();
        if dm {
            authors.truncate(1);
        }
        let group_id = match Uuid::parse_str(channel) {
            Ok(id) if !dm => id.as_bytes().to_vec(),
            _ => vec![],
        };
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
        for author in &authors {
            let theirs = dm_channel(me, author);
            let op = Op {
                channel: if dm { channel } else { &theirs },
                peer: (!dm).then_some(author),
                payload: payload.clone(),
                kind: "chat_payload",
                retry_of: None,
            };
            queue(&tx, me, op, now)?;
        }
        tx.commit()?;
        Ok(authors.len())
    }
}
