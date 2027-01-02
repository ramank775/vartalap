//! What this phone sends: the queue it goes out from, sealed, and what the
//! server says to it (the Dart `SyncScheduler`).

use std::collections::{BTreeSet, HashMap, HashSet};

use base64::{prelude::BASE64_STANDARD, Engine};
use prost::Message;
use rusqlite::{params, Connection, OptionalExtension, TransactionBehavior};
use serde_json::json;
use uuid::Uuid;
use vartalap_crypto::{self as crypto, Context, Version};

use crate::envelope::{dm_channel, is_dm, new_id, user_bytes, AGAIN};
use crate::wire::{self, ws_envelope::Body};
use crate::{resend, App, Error, Keys, Marks, Me, Result, Store};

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
}

/// Our key for a group, in one of the two versions, and who it is handed to.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
struct Hand {
    version: Version,
    group: String,
    member: String,
}

/// One in a [`Batch`], by its op id: the member has it once the server does.
type Key = (String, Hand);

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

/// A group key's envelope: its class, silent.
const GROUP_KEY: u32 = 3 << 1 | 1;
/// One that asks for an op again: its sender must wake to answer.
const RESEND: u32 = 4 << 1;

impl Queued {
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

/// What became of an op that is due.
enum Prepared {
    /// Sealed and marked as on its way, with the group keys ahead of it.
    Ready(Vec<wire::Envelope>, Vec<Key>),
    /// Too many keys for one request: these first, then the op is prepared again.
    Keys(Vec<wire::Envelope>, Vec<Key>),
    /// The session with these people is still to be started.
    Wants(Vec<String>),
    /// It cannot be sealed now: as if it had been sent and not got there.
    Unsealed(&'static str),
    /// It could never be sent.
    Never(&'static str),
    /// To ourselves, so it is where it goes.
    Kept,
}

/// What the server said when asked for someone's keys.
#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) enum Asked {
    /// They have none: a phone that never signed in since the encryption.
    HasNone,
    /// Nothing of use.
    NoAnswer,
}

/// Of the sending under way.
#[derive(Default)]
pub(crate) struct Sending {
    /// Whose keys were asked for in vain.
    asked: HashMap<String, Asked>,
    /// Whose keys to ask for.
    wanted: BTreeSet<String>,
    /// Group keys that went out ahead on their own.
    handed: HashSet<Hand>,
    /// Group keys on their way.
    keys: HashMap<String, Hand>,
}

impl Sending {
    /// The connection is gone, and with it the word on what was on its way.
    pub(crate) fn cut_off(&mut self) {
        self.handed.clear();
        self.keys.clear();
    }

    /// All that was due went, or was put off: what is due next asks anew.
    pub(crate) fn rest(&mut self) {
        self.asked.clear();
        self.handed.clear();
    }
}

/// What [group] is written to in: the new version once every phone in it is
/// (§6a.9), which those who have our key in it are. Another phone of theirs that
/// is not asks for what it cannot open, and has the key no more. And whose keys
/// would tell: with them first, no one is handed a key for nothing.
fn group_version(
    records: &Keys,
    sending: &Sending,
    group: &str,
    members: &[String],
) -> Result<(Version, Vec<String>)> {
    if !crypto::takes_quantum(records)? {
        return Ok((Version::Old, vec![]));
    }
    let held = resend::holders(records, Version::New, group)?.unwrap_or_default();
    let mut wants = vec![];
    for member in members.iter().filter(|member| !held.contains(member)) {
        match crypto::session_device(records, member)? {
            Some(device) => {
                if crypto::version(records, member, &device)? != Some(Version::New) {
                    return Ok((Version::Old, vec![]));
                }
            }
            None => match sending.asked.get(member) {
                None => wants.push(member.clone()),
                // no phone that could read it either way
                Some(Asked::HasNone) => {}
                Some(Asked::NoAnswer) => return Ok((Version::Old, vec![])),
            },
        }
    }
    Ok((Version::New, wants))
}

fn prepare<A: App>(
    app: &A,
    db: &Connection,
    me: &Me,
    sending: &Sending,
    op: &Queued,
    now: i64,
) -> Result<Prepared> {
    let dm = is_dm(&op.channel);
    // ponytail: one phone per account; linked devices would get these
    if op.channel == dm_channel(&me.user, &me.user) {
        return Ok(Prepared::Kept);
    }
    let peer = match &op.peer {
        None if dm => app.peer(db, &me.user, &op.channel)?,
        peer => peer.clone(),
    };
    // the server derives a DM's id from the two, and would refuse another
    if dm != peer.is_some()
        || peer
            .as_ref()
            .is_some_and(|p| dm_channel(&me.user, p) != op.channel)
    {
        return Ok(Prepared::Never("forbidden"));
    }
    let marks = if op.is_resend_request() {
        Marks {
            flags: RESEND,
            ..Default::default()
        }
    } else {
        app.marks(&op.kind, &op.payload)
    };
    let mut envelopes = vec![];
    let mut keys = vec![];
    let mut records = Keys {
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
        let mut payload = op.payload.clone();
        if crypto::takes_quantum(&records)? {
            app.flag_quantum(&mut payload);
        }
        let sealed = if let Some(peer) = &peer {
            if crypto::session_device(&records, peer)?.is_none() {
                return Ok(match sending.asked.get(peer) {
                    None => Prepared::Wants(vec![peer.clone()]),
                    Some(Asked::HasNone) => Prepared::Unsealed("seal_failed:no_keys"),
                    Some(Asked::NoAnswer) => Prepared::Unsealed("seal_failed:no_answer"),
                });
            }
            let context = context(&op.op_id, &op.channel, peer, marks.ttl_sec);
            let (sealed, changed) =
                crypto::seal_dm(&mut records, &context, &payload, retry_of, None)?;
            if changed {
                app.new_identity(db, peer, now)?;
            }
            sealed
        } else {
            let group = &op.channel;
            let mut members = app.members(db, group)?;
            members.retain(|member| *member != me.user);
            members.sort();
            let (version, wants) = group_version(&records, sending, group, &members)?;
            if !wants.is_empty() {
                return Ok(Prepared::Wants(wants));
            }
            let mut holders = resend::holders(&records, version, group)?.unwrap_or_default();
            if holders.iter().any(|holder| !members.contains(holder)) {
                crypto::drop_group_key(&mut records, group, &me.user, &me.device, version)?;
                holders.clear();
                resend::set_holders(&mut records, version, group, vec![])?;
            }
            let hand = |member: &String| Hand {
                version,
                group: group.clone(),
                member: member.clone(),
            };
            members.retain(|member| {
                !holders.contains(member) && !sending.handed.contains(&hand(member))
            });
            let mut wants = vec![];
            let mut without = vec![];
            for member in &members {
                if crypto::session_device(&records, member)?.is_none() {
                    match sending.asked.get(member) {
                        None => wants.push(member.clone()),
                        // their phone asks for the key when it has one
                        Some(Asked::HasNone) => without.push(member.clone()),
                        Some(Asked::NoAnswer) => {
                            return Ok(Prepared::Unsealed("seal_failed:no_answer"))
                        }
                    }
                }
            }
            if !wants.is_empty() {
                return Ok(Prepared::Wants(wants));
            }
            members.retain(|member| !without.contains(member));
            let key = crypto::group_key(&mut records, group, &me.user, &me.device, version)?;
            let alone = members.len() >= MOST;
            members.truncate(MOST);
            for member in members {
                let op_id = new_id(&me.user, now);
                let context = context(&op_id, &dm_channel(&me.user, &member), &member, 0);
                let (sealed, _) = crypto::seal_dm(&mut records, &context, &key, "", None)?;
                envelopes.push(envelope(&op_id, "", Some(&member), sealed, GROUP_KEY, 0)?);
                keys.push((op_id, hand(&member)));
            }
            if alone {
                return Ok(Prepared::Keys(envelopes, keys));
            }
            let context = context(&op.op_id, group, "", marks.ttl_sec);
            crypto::seal_group(&mut records, &context, &payload, retry_of, version)?
        };
        // with keys ahead of it, it is sealed anew if it must go again: they
        // would not open one sealed before
        if keys.is_empty() {
            db.prepare_cached("UPDATE outbound_ops SET sealed_payload = ? WHERE op_id = ?")?
                .execute(params![sealed, op.op_id])?;
        }
        if !marks.fleeting {
            let mut sent = match &op.retry_of {
                Some(first) => json!({ "of": first }),
                None => json!({
                    "ch": op.channel,
                    "kind": op.kind,
                    "peer": peer,
                    "payload": BASE64_STANDARD.encode(&op.payload),
                }),
            };
            if marks.ttl_sec > 0 {
                sent["ttl"] = marks.ttl_sec.into();
            }
            resend::remember_sent(&mut records, &op.op_id, sent, now)?;
        }
        sealed
    };
    leaves(app, db, op, now)?;
    let peer = peer.as_deref();
    let again = op.retry_of.as_ref().map_or(0, |_| AGAIN);
    let (flags, ttl_sec) = (marks.flags | again, marks.ttl_sec);
    envelopes.push(envelope(
        &op.op_id,
        &op.channel,
        peer,
        payload,
        flags,
        ttl_sec,
    )?);
    Ok(Prepared::Ready(envelopes, keys))
}

/// [op] is on its way, for one more time.
fn leaves<A: App>(app: &A, db: &Connection, op: &Queued, now: i64) -> Result<()> {
    db.prepare_cached(
        "UPDATE outbound_ops
            SET status = 'in_flight', dispatched_at = ?, attempts = attempts + 1
          WHERE op_id = ?",
    )?
    .execute(params![now, op.op_id])?;
    match &op.message {
        Some(message) => app.leaving(db, message, now),
        None => Ok(()),
    }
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

impl<A: App> Store<A> {
    /// The sending starts anew: whose keys could not be had is asked for again.
    pub fn begin_sending(&mut self) {
        self.sending = Sending::default();
    }

    /// Seals what is due, in one request's worth. None when nothing is left
    /// that can go now: see [`Store::wanted`] and [`Store::unsent`].
    pub fn next_batch(&mut self, now: i64) -> Result<Option<Batch>> {
        self.gather(now, false)
    }

    /// What we wrote to ourselves needs no server.
    pub(crate) fn keep_notes(&mut self, now: i64) -> Result<()> {
        self.gather(now, true).map(drop)
    }

    fn gather(&mut self, now: i64, only_notes: bool) -> Result<Option<Batch>> {
        let mut batch = Batch::default();
        let mut envelopes = vec![];
        let notes = dm_channel(&self.me.user, &self.me.user);
        // the next op of a chat is due once the one before it is out of the way
        let mut settled = true;
        'full: while settled && envelopes.is_empty() {
            settled = false;
            for op in due(&self.db, now)? {
                if self.for_app.contains(&op.op_id) || (only_notes && op.channel != notes) {
                    continue;
                }
                let tx = self
                    .db
                    .transaction_with_behavior(TransactionBehavior::Immediate)?;
                // a notification's button sends too, beside the running app
                if !is_waiting(&tx, &op.op_id)? {
                    continue;
                }
                let prepared = prepare(&self.app, &tx, &self.me, &self.sending, &op, now);
                let log = &mut self.log;
                let (new, keys, whole) = match prepared {
                    Ok(Prepared::Ready(new, keys)) => (new, keys, true),
                    Ok(Prepared::Keys(new, keys)) => (new, keys, false),
                    Ok(Prepared::Wants(people)) => {
                        self.sending.wanted.extend(people);
                        continue;
                    }
                    Ok(Prepared::Kept) => {
                        sent(&self.app, &tx, &op.op_id, now, now)?;
                        if let (Some(message), "chat_payload") = (&op.message, &op.kind[..]) {
                            self.app.kept(&tx, message, now)?;
                        }
                        tx.commit()?;
                        settled = true;
                        continue;
                    }
                    Ok(Prepared::Never(why)) => {
                        leaves(&self.app, &tx, &op, now)?;
                        fail(&self.app, &tx, &op.op_id, "rejected", why, now)?;
                        log.push(format!("SyncScheduler: rejected op={} ({why})", op.op_id));
                        tx.commit()?;
                        settled = true;
                        continue;
                    }
                    Ok(Prepared::Unsealed(why)) => {
                        let line = format!("SyncScheduler: could not seal op={}: {why}", op.op_id);
                        log.push(line);
                        leaves(&self.app, &tx, &op, now)?;
                        retry(&self.app, &tx, log, &op.op_id, why, None, now)?;
                        tx.commit()?;
                        settled = true;
                        continue;
                    }
                    // one op that cannot be sealed must not hold up the rest; what
                    // sealing it wrote goes with the transaction
                    Err(Error::Crypto(
                        why @ (crypto::Error::Invalid(_)
                        | crypto::Error::Refused(_)
                        | crypto::Error::NoSession),
                    )) => {
                        drop(tx);
                        let tx = self
                            .db
                            .transaction_with_behavior(TransactionBehavior::Immediate)?;
                        log.push(format!(
                            "SyncScheduler: could not seal op={}: {why}",
                            op.op_id
                        ));
                        leaves(&self.app, &tx, &op, now)?;
                        retry(&self.app, &tx, log, &op.op_id, "seal_failed", None, now)?;
                        tx.commit()?;
                        settled = true;
                        continue;
                    }
                    Err(why) => return Err(why),
                };
                if envelopes.len() + new.len() > MOST {
                    break 'full; // not committed: it is the next batch's first
                }
                tx.commit()?;
                envelopes.extend(new);
                if whole {
                    log.push(format!("SyncScheduler: sent op={}", op.op_id));
                    batch.ops.push(op.op_id);
                } else {
                    let handed = keys.iter().map(|(_, hand)| hand.clone());
                    self.sending.handed.extend(handed);
                }
                self.sending.keys.extend(keys);
            }
        }
        if envelopes.is_empty() {
            return Ok(None);
        }
        batch.frame = wire::WsEnvelope {
            r#type: wire::WsType::WsOp.into(),
            body: Some(Body::Ops(wire::EnvelopeBatch { envelopes })),
        }
        .encode_to_vec();
        Ok(Some(batch))
    }

    /// Seals what is only worth anything now, as that someone is typing: not
    /// queued, and None if it would take a key handed out first.
    pub fn seal_passing(
        &mut self,
        op_id: &str,
        channel: &str,
        payload: &[u8],
    ) -> Result<Option<Vec<u8>>> {
        let tx = self
            .db
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let (me, app) = (&self.me, &self.app);
        let peer = match is_dm(channel) {
            true => Some(app.peer(&tx, &me.user, channel)?.unwrap_or_default()),
            false => None,
        };
        let mut records = Keys {
            db: &tx,
            cipher: &me.cipher,
        };
        let context = Context {
            op_id: op_id.into(),
            channel_id: channel.into(),
            sender_user: me.user.clone(),
            sender_device: me.device.clone(),
            peer: peer.clone().unwrap_or_default(),
            ephemeral: true,
            ttl_sec: 0,
        };
        let sealed = if let Some(peer) = peer {
            if crypto::session_device(&records, &peer)?.is_none() {
                return Ok(None);
            }
            crypto::seal_dm(&mut records, &context, payload, "", None)?.0
        } else {
            let mut members = app.members(&tx, channel)?;
            members.retain(|member| *member != me.user);
            members.sort();
            let (version, _) = group_version(&records, &self.sending, channel, &members)?;
            let mut holders = resend::holders(&records, version, channel)?.unwrap_or_default();
            holders.sort();
            if holders.is_empty() || holders != members {
                return Ok(None);
            }
            crypto::seal_group(&mut records, &context, payload, "", version)?
        };
        tx.commit()?;
        Ok(Some(sealed))
    }

    /// Whose keys [`Store::next_batch`] found missing: ask the server, and say
    /// what it gave ([`Store::start_session`], [`Store::no_keys`]).
    pub fn wanted(&mut self) -> Vec<String> {
        std::mem::take(&mut self.sending.wanted)
            .into_iter()
            .collect()
    }

    /// [user]'s phone [device] can be written to, on the [keys] claimed for it.
    pub fn start_session(
        &mut self,
        user: &str,
        device: &str,
        keys: &crypto::Bundle,
        now: i64,
    ) -> Result<()> {
        let tx = self
            .db
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let mut records = Keys {
            db: &tx,
            cipher: &self.me.cipher,
        };
        // One is there already, or came meanwhile: only the new version is worth
        // another (§6a.9). Without a key for that, they stay as they are.
        match crypto::version(&records, user, device)? {
            Some(Version::Old) if keys.quantum.is_none() => {
                self.staying.insert(user.into());
                return Ok(());
            }
            Some(Version::New) => return Ok(()),
            _ => {}
        }
        match crypto::start_session(&mut records, user, device, keys) {
            Ok(changed) => {
                if changed {
                    self.app.new_identity(&tx, user, now)?;
                }
                tx.commit()?;
            }
            Err(why @ crypto::Error::Storage(_)) => return Err(why.into()),
            // keys that do not hold: as if there had been no answer
            Err(_) => {
                drop(tx);
                self.no_keys(user, Asked::NoAnswer);
            }
        }
        Ok(())
    }

    pub(crate) fn no_keys(&mut self, user: &str, why: Asked) {
        self.sending.asked.insert(user.into(), why);
    }

    /// The server's answer to [batch], a `WsEnvelope` with its acks. An op it
    /// says nothing of goes again.
    pub fn answered(&mut self, batch: &Batch, reply: &[u8], now: i64) -> Result<()> {
        let acks = match wire::WsEnvelope::decode(reply) {
            Ok(wire::WsEnvelope {
                body: Some(Body::Acks(batch)),
                ..
            }) => batch.acks,
            _ => vec![],
        };
        self.settle(&acks, now)?;
        let has_ack = |op_id: &String| {
            Uuid::parse_str(op_id).is_ok_and(|id| acks.iter().any(|a| a.op_id == id.as_bytes()))
        };
        let silent: Vec<_> = batch.ops.iter().filter(|op| !has_ack(op)).collect();
        self.go_again(&silent, "no_answer", now)
    }

    /// What the server says to ops (§8), and to the group keys ahead of them.
    /// What it turned down is undone.
    pub(crate) fn settle(&mut self, acks: &[wire::Ack], now: i64) -> Result<()> {
        if acks.is_empty() {
            return Ok(());
        }
        let tx = self
            .db
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        for ack in acks {
            let Ok(op_id) = Uuid::from_slice(&ack.op_id).map(|id| id.to_string()) else {
                continue;
            };
            let outcome = ack.outcome();
            if let Some(hand) = self.sending.keys.remove(&op_id) {
                if outcome == wire::AckOutcome::AckSuccess {
                    let mut records = Keys {
                        db: &tx,
                        cipher: &self.me.cipher,
                    };
                    resend::add_holder(&mut records, hand.version, &hand.group, &hand.member)?;
                }
                continue;
            }
            let why = |other: &'static str| match &ack.reason[..] {
                "" => other.to_string(),
                reason => reason.to_string(),
            };
            let said = match outcome {
                wire::AckOutcome::AckSuccess => {
                    let at = match ack.server_timestamp_ms {
                        0 => now,
                        ms => ms as i64,
                    };
                    if !sent(&self.app, &tx, &op_id, at, now)? {
                        continue; // said before
                    }
                    format!("ok at {at}")
                }
                wire::AckOutcome::AckTransient => {
                    let after = (ack.retry_after_ms > 0).then_some(ack.retry_after_ms as i64);
                    let why = why("transient");
                    retry(&self.app, &tx, &mut self.log, &op_id, &why, after, now)?;
                    format!("retry later ({why})")
                }
                wire::AckOutcome::AckPermanent => {
                    let why = why("refused");
                    fail(&self.app, &tx, &op_id, "rejected", &why, now)?;
                    format!("rejected ({why})")
                }
                // signed out: not for us to say, and not its fault
                _ => {
                    again(&tx, &op_id, &why("auth_failure"), now)?;
                    self.for_app.insert(op_id.clone());
                    "auth failure".into()
                }
            };
            self.log
                .push(format!("SyncScheduler: ack op={op_id} {said}"));
        }
        tx.commit()?;
        Ok(())
    }

    /// [batch] got no answer, so what is in it goes again.
    pub fn unanswered(&mut self, batch: &Batch, now: i64) -> Result<()> {
        self.go_again(&batch.ops.iter().collect::<Vec<_>>(), "network_error", now)
    }

    fn go_again(&mut self, ops: &[&String], why: &str, now: i64) -> Result<()> {
        let tx = self
            .db
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        for op_id in ops {
            retry(&self.app, &tx, &mut self.log, op_id, why, None, now)?;
        }
        tx.commit()?;
        Ok(())
    }

    /// Lines for the tester log since the last time, worded as the app's:
    /// scripts/tick_times.py reads both.
    pub fn take_log(&mut self) -> Vec<String> {
        std::mem::take(&mut self.log)
    }

    /// When the next op that has to wait is due.
    pub(crate) fn next_due(&self, now: i64) -> Result<Option<i64>> {
        Ok(self.db.query_row(
            "SELECT MIN(next_retry_at) FROM outbound_ops
              WHERE status IN ('pending', 'retrying') AND transport = 'ws'
                AND next_retry_at > ?",
            [now],
            |row| row.get(0),
        )?)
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

/// Nobody else took [op_id] up since we found it due.
fn is_waiting(db: &Connection, op_id: &str) -> Result<bool> {
    let waiting =
        "SELECT 1 FROM outbound_ops WHERE op_id = ? AND status IN ('pending', 'retrying')";
    Ok(db.prepare_cached(waiting)?.exists([op_id])?)
}

/// The server has [op_id] since [at]. Not so if that is known already.
fn sent<A: App>(app: &A, db: &Connection, op_id: &str, at: i64, now: i64) -> Result<bool> {
    let gone = db
        .prepare_cached(
            "DELETE FROM outbound_ops WHERE op_id = ? RETURNING kind, target_message_id",
        )?
        .query_row([op_id], |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, Option<String>>(1)?))
        })
        .optional()?;
    // a receipt or a re-send has no message of its own
    if let Some((kind, Some(message))) = &gone {
        app.sent(db, kind, message, at, now)?;
    }
    Ok(gone.is_some())
}

/// An op goes this many times at most, and for this long.
const ATTEMPTS: i64 = 10;
const AGE_MS: i64 = 48 * 60 * 60 * 1000;

/// [op_id] goes again after [after] ms, or after a wait that doubles with each
/// try: 1 s, 2 s, up to 5 minutes, and a little by chance. Or not, after too
/// many.
fn retry<A: App>(
    app: &A,
    db: &Connection,
    log: &mut Vec<String>,
    op_id: &str,
    why: &str,
    after: Option<i64>,
    now: i64,
) -> Result<()> {
    let tried = db
        .prepare_cached("SELECT attempts, created_at FROM outbound_ops WHERE op_id = ?")?
        .query_row([op_id], |row| {
            Ok((row.get::<_, i64>(0)?, row.get::<_, i64>(1)?))
        })
        .optional()?;
    let Some((attempts, since)) = tried else {
        return Ok(());
    };
    if attempts >= ATTEMPTS || now - since >= AGE_MS {
        log.push(format!("SyncScheduler: gave up on op={op_id}: {why}"));
        return fail(app, db, op_id, "dead_letter", why, now);
    }
    let wait = after.unwrap_or_else(|| {
        let mut chance = [0; 1];
        getrandom::fill(&mut chance).expect("the phone has randomness");
        let nominal = (1000 << (attempts - 1).clamp(0, 9)).min(300_000);
        nominal + nominal * 3 / 10 * i64::from(chance[0]) / 255
    });
    again(db, op_id, why, now + wait)
}

fn again(db: &Connection, op_id: &str, why: &str, at: i64) -> Result<()> {
    db.prepare_cached(
        "UPDATE outbound_ops
            SET status = 'retrying', next_retry_at = ?, last_error = ?, dispatched_at = NULL
          WHERE op_id = ?",
    )?
    .execute(params![at, why, op_id])?;
    Ok(())
}

/// [op_id] will never get there: its row stays, [status] and why, for the app to
/// say so, and what it did here is undone.
fn fail<A: App>(
    app: &A,
    db: &Connection,
    op_id: &str,
    status: &str,
    why: &str,
    now: i64,
) -> Result<()> {
    let failed = db
        .prepare_cached(
            "UPDATE outbound_ops SET status = ?, last_error = ?, dispatched_at = NULL
              WHERE op_id = ? RETURNING kind, target_message_id",
        )?
        .query_row([status, why, op_id], |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, Option<String>>(1)?))
        })
        .optional()?;
    match failed {
        Some((kind, Some(message))) => app.failed(db, op_id, &kind, &message, now),
        _ => Ok(()),
    }
}
