//! What this phone sends: receipts and other ops for what it received, and the
//! queue they go out from (the Dart `SyncScheduler`).

use base64::{prelude::BASE64_STANDARD, Engine};
use prost::Message;
use rusqlite::{params, Connection, OptionalExtension, TransactionBehavior};
use serde_json::json;
use uuid::Uuid;
use vartalap_crypto::{self as crypto, Context, Version};

use crate::envelope::{dm_channel, is_dm, new_id, user_bytes};
use crate::messages::{self, latest_from_others};
use crate::proto::payload::{ChatPayload, ChatPayloadType as Type};
use crate::proto::wire::{self, ws_envelope::Body};
use crate::{channels, sealed, Error, Me, Result, Store, Table};

/// An op for the queue the app sends from (`outbound_ops`).
pub struct Op<'a> {
    pub channel: &'a str,
    pub peer: Option<&'a str>,
    pub payload: Vec<u8>,
    pub kind: &'a str,
    pub retry_of: Option<&'a str>,
}

/// Its op id.
pub fn queue(db: &Connection, me: &str, op: Op, now: i64) -> Result<String> {
    let id = new_id(me, now);
    db.prepare_cached(
        "INSERT INTO outbound_ops
           (op_id, transport, kind, resource_id, target_channel_id, peer, payload,
            retry_of, status, next_retry_at, created_at)
         VALUES (?1, 'ws', ?2, ?3, ?3, ?4, ?5, ?6, 'pending', ?7, ?7)",
    )?
    .execute(params![
        id,
        op.kind,
        op.channel,
        op.peer,
        op.payload,
        op.retry_of,
        now
    ])?;
    Ok(id)
}

impl Store {
    /// Whether something from someone else in [channel] can be read here and its
    /// author was not told so.
    pub fn owes_receipt(&self, channel: &str) -> Result<bool> {
        Ok(self
            .db
            .prepare_cached(
                "SELECT 1 FROM messages
                  WHERE channel_id = ? AND author_user_id != ? AND message_state = 'sent'
                    AND tombstoned = 0
                    AND COALESCE(content_type, '') NOT IN (
                      'application/x-vartalap-group-event', 'application/x-vartalap-undecrypted')",
            )?
            .exists([channel, &self.me.user])?)
    }

    /// Queues the receipt for everything in [channel] from others that has none
    /// of its kind yet: `delivered`, or [read], which is both. A group's goes
    /// over 1:1 to each author it is for (decision 218). The ops queued, and
    /// the server time they are up to.
    ///
    /// The state of a message from someone else is the receipt it got.
    pub fn queue_receipts(
        &mut self,
        channel: &str,
        read: bool,
        now: i64,
    ) -> Result<(Vec<String>, i64)> {
        let dm = is_dm(channel);
        // decision 223: with read receipts off a DM is only told delivered
        let read = read && (self.read_receipts || !dm);
        let tx = self
            .db
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let me = &self.me.user;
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
}

/// The most envelopes the server takes in one frame (§19).
const MOST: usize = 20;

/// Ops to go out in one request, sealed.
#[derive(Debug, Default)]
pub struct Batch {
    /// The `WsEnvelope` for `POST /wss/ops` (§5.11). The server takes its
    /// envelopes in order, so a group's key is there before what it opens.
    pub frame: Vec<u8>,
    /// The queued ops in it.
    pub ops: Vec<String>,
    keys: Vec<Key>,
}

/// A group key in a [`Batch`], for a member who has it once the server does.
#[derive(Debug)]
struct Key {
    op_id: String,
    group: String,
    member: String,
}

/// A row of `outbound_ops`.
struct Queued {
    op_id: String,
    kind: String,
    channel: String,
    message: Option<String>,
    peer: Option<String>,
    payload: Vec<u8>,
    sealed: Option<Vec<u8>>,
    retry_of: Option<String>,
}

/// How an op's envelope is marked: its class, whether it is silent, and how
/// long the server keeps it (0: as long as it can). The Dart `frameClassOf`,
/// `liveLocationWire` and `ttlSecOf`.
struct Marks {
    flags: u32,
    ttl_sec: u32,
    /// Stale before anyone could ask for it again (§21).
    position: bool,
}

const SILENT: u32 = 1;
const MESSAGE: u32 = 0;
const MUTATION: u32 = 1 << 1 | SILENT;
const RECEIPT: u32 = 2 << 1 | SILENT;
const GROUP_KEY: u32 = 3 << 1 | SILENT;
const RESEND: u32 = 4 << 1;
const LOCATION: u32 = 7 << 1;

impl Queued {
    fn marks(&self) -> Marks {
        let marks = |flags, ttl_sec| Marks {
            flags,
            ttl_sec,
            position: false,
        };
        if self.kind != "chat_payload" {
            return marks(MUTATION, 0);
        }
        if self.is_resend_request() {
            return marks(RESEND, 0);
        }
        let Ok(chat) = ChatPayload::decode(&self.payload[..]) else {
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
                position: true,
                ..marks(LOCATION | SILENT, 15 * MINUTE)
            },
            Type::TypeLiveLocationStop => marks(LOCATION | SILENT, 8 * 60 * MINUTE),
            Type::TypeLiveLocationControl => marks(LOCATION, 60 * MINUTE),
            Type::TypeLiveLocationPermission => marks(LOCATION | SILENT, 0),
            Type::TypeMessageCreate => marks(MESSAGE, chat.timer_sec),
            _ => marks(MESSAGE, 0),
        }
    }

    /// Queued as it goes out: it holds only ids.
    fn is_resend_request(&self) -> bool {
        self.payload.first() == Some(&0x45)
    }
}

/// The ops that can go now, the oldest of each chat (the Dart
/// `selectDispatchable`): one at a time keeps a sender's ops in order.
fn due(db: &Connection, now: i64) -> Result<Vec<Queued>> {
    let mut query = db.prepare_cached(
        "SELECT op_id, kind, resource_id, target_message_id, peer, payload, sealed_payload,
                retry_of
           FROM outbound_ops o1
          WHERE o1.status IN ('pending', 'retrying') AND o1.transport = 'ws'
            AND o1.next_retry_at <= ?
            AND NOT EXISTS (
              SELECT 1 FROM outbound_ops o2
               WHERE o2.resource_id = o1.resource_id AND o2.rowid < o1.rowid
                 AND o2.status IN ('pending', 'in_flight', 'retrying'))
          ORDER BY o1.resource_id, o1.rowid",
    )?;
    let rows = query.query_map([now], |row| {
        Ok(Queued {
            op_id: row.get(0)?,
            kind: row.get(1)?,
            channel: row.get(2)?,
            message: row.get(3)?,
            peer: row.get(4)?,
            payload: row.get(5)?,
            sealed: row.get(6)?,
            retry_of: row.get(7)?,
        })
    })?;
    Ok(rows.collect::<rusqlite::Result<_>>()?)
}

/// What [op] puts on the wire, sealed and marked as on its way; none when only
/// the app can send it (it needs someone's keys from the server, or could never
/// be sent as it is).
fn prepare(
    db: &Connection,
    me: &Me,
    op: &Queued,
    now: i64,
) -> Result<Option<(Vec<wire::Envelope>, Vec<Key>)>> {
    let dm = is_dm(&op.channel);
    let peer = match &op.peer {
        None if dm => channels::dm_peer(db, &me.user, &op.channel)?,
        peer => peer.clone(),
    };
    if dm != peer.is_some()
        || peer
            .as_ref()
            .is_some_and(|p| dm_channel(&me.user, p) != op.channel)
    {
        return Ok(None);
    }
    let marks = op.marks();
    let mut envelopes = vec![];
    let mut keys = vec![];
    let mut records = Table {
        db,
        cipher: &me.cipher,
    };
    let payload = if op.is_resend_request() {
        op.payload.clone()
    } else if let Some(sealed) = &op.sealed {
        sealed.clone()
    } else {
        let context = |op_id: &str, channel: &str, peer: &str, ttl_sec| Context {
            op_id: op_id.into(),
            channel_id: channel.into(),
            sender_user: me.user.clone(),
            sender_device: me.device.clone(),
            peer: peer.into(),
            ephemeral: false,
            ttl_sec,
        };
        let retry_of = op.retry_of.as_deref().unwrap_or_default();
        let sealed = if let Some(peer) = &peer {
            if crypto::session_device(&records, peer)?.is_none() {
                return Ok(None);
            }
            let context = context(&op.op_id, &op.channel, peer, marks.ttl_sec);
            let (sealed, changed) =
                crypto::seal_dm(&mut records, &context, &op.payload, retry_of, None)?;
            if changed {
                channels::note_new_identity(db, peer, now)?;
            }
            sealed
        } else {
            let group = &op.channel;
            let mut members = channels::members(db, group)?;
            members.retain(|member| *member != me.user);
            members.sort();
            let mut holders = sealed::holders(&records, group)?.unwrap_or_default();
            if holders.iter().any(|holder| !members.contains(holder)) {
                crypto::drop_group_key(&mut records, group, &me.user, &me.device)?;
                holders.clear();
                sealed::set_holders(&mut records, group, vec![])?;
            }
            // ponytail: always the old version; a group moves to the new one
            // when every phone in it has, which no build can do yet
            let key = crypto::group_key(&mut records, group, &me.user, &me.device, Version::Old)?;
            for member in members {
                if holders.contains(&member) {
                    continue;
                }
                if crypto::session_device(&records, &member)?.is_none() {
                    return Ok(None);
                }
                let op_id = new_id(&me.user, now);
                let context = context(&op_id, &dm_channel(&me.user, &member), &member, 0);
                let (sealed, _) = crypto::seal_dm(&mut records, &context, &key, "", None)?;
                envelopes.push(envelope(&op_id, "", Some(&member), sealed, GROUP_KEY, 0)?);
                keys.push(Key {
                    op_id,
                    group: group.clone(),
                    member,
                });
            }
            let context = context(&op.op_id, group, "", marks.ttl_sec);
            crypto::seal_group(&mut records, &context, &op.payload, retry_of, Version::Old)?
        };
        // with keys ahead of it, it is sealed anew if it must go again: they
        // would not open one sealed before
        if keys.is_empty() {
            db.prepare_cached("UPDATE outbound_ops SET sealed_payload = ? WHERE op_id = ?")?
                .execute(params![sealed, op.op_id])?;
        }
        // one that is sent again is not sent a third time
        if op.retry_of.is_none() && !marks.position {
            let mut sent = json!({
                "ch": op.channel,
                "kind": op.kind,
                "peer": peer,
                "payload": BASE64_STANDARD.encode(&op.payload),
            });
            if marks.ttl_sec > 0 {
                sent["ttl"] = marks.ttl_sec.into();
            }
            sealed::remember_sent(&mut records, &op.op_id, sent, now)?;
        }
        sealed
    };
    db.prepare_cached(
        "UPDATE outbound_ops
            SET status = 'in_flight', dispatched_at = ?, attempts = attempts + 1
          WHERE op_id = ?",
    )?
    .execute(params![now, op.op_id])?;
    db.prepare_cached(
        "UPDATE messages SET message_state = 'sending', state_updated_at = ?
          WHERE message_id = ? AND message_state = 'pending'",
    )?
    .execute(params![now, op.message])?;
    let peer = peer.as_deref();
    let (flags, ttl_sec) = (marks.flags, marks.ttl_sec);
    envelopes.push(envelope(
        &op.op_id,
        &op.channel,
        peer,
        payload,
        flags,
        ttl_sec,
    )?);
    Ok(Some((envelopes, keys)))
}

/// The Dart `wireEnvelope`: a DM names its peer and no channel.
fn envelope(
    op_id: &str,
    channel: &str,
    peer: Option<&str>,
    payload: Vec<u8>,
    flags: u32,
    ttl_sec: u32,
) -> Result<wire::Envelope> {
    let bytes = |id: &str| match Uuid::parse_str(id) {
        Ok(id) => Ok(id.as_bytes().to_vec()),
        Err(_) => Err(Error::Crypto(crypto::Error::Invalid("not an id"))),
    };
    Ok(wire::Envelope {
        op_id: bytes(op_id)?,
        channel_id: match peer {
            Some(_) => vec![],
            None => bytes(channel)?,
        },
        peer: peer.map(user_bytes).unwrap_or_default(),
        payload,
        flags,
        ttl_sec,
        ..Default::default()
    })
}

impl Store {
    /// Seals what is due and can go without the app, in one request's worth. None when
    /// nothing is left that can: see [`Store::unsent`].
    pub fn next_batch(&mut self, now: i64) -> Result<Option<Batch>> {
        let mut batch = Batch::default();
        let mut envelopes = vec![];
        for op in due(&self.db, now)? {
            if self.refused.contains(&op.op_id) {
                continue;
            }
            let tx = self
                .db
                .transaction_with_behavior(TransactionBehavior::Immediate)?;
            let (new, keys) = match prepare(&tx, &self.me, &op, now) {
                Ok(Some(ready)) => ready,
                // one op that cannot be sealed must not hold up the rest
                Ok(None)
                | Err(Error::Crypto(crypto::Error::Invalid(_) | crypto::Error::NoSession)) => {
                    continue;
                }
                Err(why) => return Err(why),
            };
            if envelopes.len() + new.len() > MOST {
                if envelopes.is_empty() {
                    continue; // a large group's keys: the app sends them one by one
                }
                break;
            }
            tx.commit()?;
            envelopes.extend(new);
            batch.keys.extend(keys);
            batch.ops.push(op.op_id);
        }
        if batch.ops.is_empty() {
            return Ok(None);
        }
        batch.frame = wire::WsEnvelope {
            r#type: wire::WsType::WsOp.into(),
            body: Some(Body::Ops(wire::EnvelopeBatch { envelopes })),
        }
        .encode_to_vec();
        Ok(Some(batch))
    }

    /// The server's answer to [batch], a `WsEnvelope` with its acks. An op it
    /// turned down waits for the app, which knows what to undo. Those it took,
    /// and its time for each.
    pub fn answered(
        &mut self,
        batch: &Batch,
        reply: &[u8],
        now: i64,
    ) -> Result<Vec<(String, i64)>> {
        let mut taken = vec![];
        let acks = match wire::WsEnvelope::decode(reply) {
            Ok(wire::WsEnvelope {
                body: Some(Body::Acks(batch)),
                ..
            }) => batch.acks,
            _ => vec![],
        };
        let tx = self
            .db
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let ack_of = |op_id: &str| {
            let id = Uuid::parse_str(op_id).ok()?;
            acks.iter().find(|ack| ack.op_id == id.as_bytes())
        };
        for op_id in &batch.ops {
            let Some(ack) = ack_of(op_id) else {
                retry(&tx, op_id, "no_answer", None, now)?;
                continue;
            };
            let reason = |other: &'static str| match &ack.reason[..] {
                "" => other.to_string(),
                reason => reason.to_string(),
            };
            match ack.outcome() {
                wire::AckOutcome::AckSuccess => {
                    let at = match ack.server_timestamp_ms {
                        0 => now,
                        ms => ms as i64,
                    };
                    sent(&tx, op_id, at, now)?;
                    taken.push((op_id.clone(), at));
                }
                wire::AckOutcome::AckTransient => {
                    let after = (ack.retry_after_ms > 0).then_some(ack.retry_after_ms as i64);
                    retry(&tx, op_id, &reason("transient"), after, now)?;
                }
                _ => {
                    retry(&tx, op_id, &reason("refused"), Some(0), now)?;
                    self.refused.insert(op_id.clone());
                }
            }
        }
        let mut records = Table {
            db: &tx,
            cipher: &self.me.cipher,
        };
        for key in &batch.keys {
            let there = ack_of(&key.op_id).map(|ack| ack.outcome());
            if there == Some(wire::AckOutcome::AckSuccess) {
                sealed::add_holder(&mut records, &key.group, &key.member)?;
            }
        }
        tx.commit()?;
        Ok(taken)
    }

    /// [batch] got no answer, so what is in it goes again.
    pub fn unanswered(&mut self, batch: &Batch, now: i64) -> Result<()> {
        let tx = self
            .db
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        for op_id in &batch.ops {
            retry(&tx, op_id, "network_error", None, now)?;
        }
        tx.commit()?;
        Ok(())
    }

    /// When the next op still to send is due: now or before for one that
    /// waits for the app. None: nothing is left.
    pub fn unsent(&self) -> Result<Option<i64>> {
        Ok(self.db.query_row(
            "SELECT MIN(CASE status WHEN 'in_flight' THEN 0 ELSE next_retry_at END)
               FROM outbound_ops WHERE status IN ('pending', 'in_flight', 'retrying')",
            [],
            |row| row.get(0),
        )?)
    }
}

/// The server has [op_id] since [at]: the Dart `_handleSuccess`.
fn sent(db: &Connection, op_id: &str, at: i64, now: i64) -> Result<()> {
    let gone = db
        .prepare_cached(
            "DELETE FROM outbound_ops WHERE op_id = ? RETURNING kind, target_message_id",
        )?
        .query_row([op_id], |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, Option<String>>(1)?))
        })
        .optional()?;
    // a receipt or a re-send has no message of its own
    let Some((kind, Some(message))) = gone else {
        return Ok(());
    };
    match &kind[..] {
        "chat_payload" => {
            db.prepare_cached(
                "UPDATE messages
                    SET message_state = CASE WHEN message_state IN ('pending', 'sending')
                                             THEN 'sent' ELSE message_state END,
                        state_updated_at = ?, server_timestamp_ms = ?
                  WHERE message_id = ?",
            )?
            .execute(params![now, at, message])?;
            messages::refresh_last(db, &message)?;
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
            .execute([&message])?;
            db.prepare_cached("DELETE FROM message_versions WHERE message_id = ?")?
                .execute([&message])?;
        }
        _ => {}
    }
    Ok(())
}

/// [op_id] goes again after [after] ms, or after a wait that doubles with each
/// try: 1 s, 2 s, up to 5 minutes, and a little by chance.
fn retry(db: &Connection, op_id: &str, why: &str, after: Option<i64>, now: i64) -> Result<()> {
    let attempts = db
        .prepare_cached("SELECT attempts FROM outbound_ops WHERE op_id = ?")?
        .query_row([op_id], |row| row.get::<_, i64>(0))
        .optional()?;
    let Some(attempts) = attempts else {
        return Ok(());
    };
    let wait = after.unwrap_or_else(|| {
        let mut chance = [0; 1];
        getrandom::fill(&mut chance).expect("the phone has randomness");
        let nominal = (1000 << (attempts - 1).clamp(0, 9)).min(300_000);
        nominal + nominal * 3 / 10 * i64::from(chance[0]) / 255
    });
    db.prepare_cached(
        "UPDATE outbound_ops
            SET status = 'retrying', next_retry_at = ?, last_error = ?, dispatched_at = NULL
          WHERE op_id = ?",
    )?
    .execute(params![now + wait, why, op_id])?;
    Ok(())
}
