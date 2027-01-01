//! The encryption's part in receiving: opening an op, asking for one that does
//! not open, and sending one of ours again. The app's Dart `MessageCrypto`.

use base64::{prelude::BASE64_STANDARD, Engine};
use rusqlite::Connection;
use serde_json::Value;
use uuid::Uuid;
use vartalap_crypto::{self as crypto, Context, Records};

use crate::channels::{self, Group};
use crate::envelope::{dm_channel, is_dm};
use crate::receive::{Effect, Opening};
use crate::sending::{self, Op};
use crate::{Envelope, Error, Me, Result, Store, Table};

/// How an op that asks for another again starts (decision 188): its id follows
/// (16 bytes) and, if that went to a group, the group's. Not encrypted: it holds
/// only ids, and the session it would be sealed on may be the broken one.
const RESEND_REQUEST: [u8; 3] = [0x45, 2, 5];

impl Store {
    /// Receives one op: opens it, stores it, and queues what must be sent back
    /// for it to be read. What is left for the app comes back; an op that fails
    /// has changed nothing and can be given again. [group]: what the server
    /// says of the op's group, once it was asked.
    pub fn receive(&mut self, env: &Envelope, group: &Group, now: i64) -> Result<Vec<Effect>> {
        let me = self.me.clone();
        let effects = self.receive_with(env, group, now, |db, env, effects| {
            open(db, &me, env, effects, now)
        })?;
        Ok(effects)
    }
}

fn context(env: &Envelope) -> Context {
    Context {
        op_id: env.op_id.clone(),
        channel_id: env.channel_id.clone(),
        sender_user: env.sender_user.clone(),
        sender_device: env.sender_device.clone(),
        peer: env.peer.clone(),
        ephemeral: env.ephemeral,
        ttl_sec: env.ttl_sec,
    }
}

fn open(
    db: &Connection,
    me: &Me,
    env: &Envelope,
    effects: &mut Vec<Effect>,
    now: i64,
) -> Result<Opening> {
    let mut records = Table {
        db,
        cipher: &me.cipher,
    };
    if let Some(asked) = env.payload.strip_prefix(&RESEND_REQUEST) {
        send_again(&mut records, &me.user, env, asked, now)?;
        return Ok(Opening::Taken);
    }
    let user = env.sender_user.clone();
    // what a failed try has written goes; the rest of the transaction stays
    db.execute_batch("SAVEPOINT opening")?;
    match crypto::open(&mut records, &me.device, &context(env), &env.payload) {
        Ok(opened) => {
            db.execute_batch("RELEASE opening")?;
            if opened.identity_changed {
                effects.push(Effect::NewIdentity { user: user.clone() });
            }
            if opened.can_move {
                let device = env.sender_device.clone();
                effects.push(Effect::CanMove { user, device });
            }
            Ok(if opened.payload.is_empty() {
                Opening::Taken
            } else {
                Opening::Read {
                    payload: opened.payload,
                    retry_of: opened.retry_of,
                }
            })
        }
        Err(why @ crypto::Error::Storage(_)) => Err(Error::Crypto(why)),
        Err(_) => {
            db.execute_batch("ROLLBACK TO opening; RELEASE opening")?;
            Ok(Opening::Never)
        }
    }
}

/// Asks [env]'s sender, on our 1:1 with them, to send it again.
pub fn ask_again(db: &Connection, me: &str, env: &Envelope, now: i64) -> Result<()> {
    let id = |text: &str| Uuid::parse_str(text).map(|id| id.as_bytes().to_vec());
    let Ok(mut asked) = id(&env.op_id) else {
        return Ok(());
    };
    if !is_dm(&env.channel_id) {
        asked.extend(id(&env.channel_id).unwrap_or_default());
    }
    let op = Op {
        channel: &dm_channel(me, &env.sender_user),
        peer: Some(&env.sender_user),
        payload: [&RESEND_REQUEST[..], &asked].concat(),
        kind: "chat_payload",
        retry_of: None,
    };
    sending::queue(db, me, op, now)?;
    Ok(())
}

/// [env]'s sender could not open one of ours: once more, sealed afresh for the
/// phone they have now, under a new op id that names the old.
fn send_again(records: &mut Table, me: &str, env: &Envelope, asked: &[u8], now: i64) -> Result<()> {
    let id = |bytes: &[u8]| Uuid::from_slice(bytes).map(|id| id.to_string());
    let (op_id, group) = match asked.len() {
        16 => (id(asked), None),
        32 => (id(&asked[..16]), id(&asked[16..]).ok()),
        _ => return Ok(()),
    };
    let op_id = op_id.unwrap_or_default();
    // only for someone it went to: a member of the group, or the DM's other
    // person, whose request comes on that DM
    let channel = match &group {
        Some(group) if channels::members(records.db, group)?.contains(&env.sender_user) => group,
        None if is_dm(&env.channel_id) => &env.channel_id,
        _ => return Ok(()),
    };
    let Some(sent) = take_sent(records, &op_id, now)? else {
        return Ok(());
    };
    if sent["ch"] != **channel {
        return Ok(());
    }
    crypto::reset_session(records, &env.sender_user, &env.sender_device)?;
    if let Some(group) = &group {
        forget_holder(records, group, &env.sender_user)?;
    }
    let payload = BASE64_STANDARD.decode(sent["payload"].as_str().unwrap_or_default());
    let op = Op {
        channel,
        peer: sent["peer"].as_str(),
        payload: payload.map_err(|_| damaged("sent"))?,
        kind: sent["kind"].as_str().unwrap_or("chat_payload"),
        retry_of: Some(&op_id),
    };
    sending::queue(records.db, me, op, now)?;
    Ok(())
}

fn damaged(what: &str) -> Error {
    Error::Crypto(crypto::Error::Storage(format!("damaged record in {what}")))
}

/// What we sent as [op_id], if it is still kept, not timed out (decision 222),
/// and was not sent again before.
fn take_sent(records: &mut Table, op_id: &str, now: i64) -> Result<Option<Value>> {
    let Some(sent) = records.read("sent", op_id)? else {
        return Ok(None);
    };
    let mut sent: Value = serde_json::from_slice(&sent).map_err(|_| damaged("sent"))?;
    let expired = match (sent["at"].as_i64(), sent["ttl"].as_i64()) {
        (Some(at), Some(ttl)) => at + ttl * 1000 <= now,
        _ => false,
    };
    if expired || sent["resent"] == true {
        return Ok(None);
    }
    sent["resent"] = true.into();
    records.write("sent", op_id, sent.to_string().as_bytes())?;
    Ok(Some(sent))
}

/// Who has our key for [group]; none if it was never sent to.
pub fn holders(records: &Table, group: &str) -> Result<Option<Vec<String>>> {
    let holders = records.read("group_key_holders", group)?;
    let holders = holders
        .map(|json| serde_json::from_slice(&json))
        .transpose();
    holders.map_err(|_| damaged("group_key_holders"))
}

pub fn set_holders(records: &mut Table, group: &str, holders: Vec<String>) -> Result<()> {
    let holders = Value::from(holders).to_string();
    Ok(records.write("group_key_holders", group, holders.as_bytes())?)
}

/// [member] has our key for [group].
pub fn add_holder(records: &mut Table, group: &str, member: &str) -> Result<()> {
    let mut held = holders(records, group)?.unwrap_or_default();
    if !held.iter().any(|holder| holder == member) {
        held.push(member.into());
        held.sort();
        set_holders(records, group, held)?;
    }
    Ok(())
}

/// [member] gets our key for [group] again with the next message to it.
fn forget_holder(records: &mut Table, group: &str, member: &str) -> Result<()> {
    let Some(mut held) = holders(records, group)? else {
        return Ok(());
    };
    held.retain(|holder| holder != member);
    set_holders(records, group, held)
}

/// Keeps what we send as [op_id] for 30 days, in case it must be sent again.
pub fn remember_sent(records: &mut Table, op_id: &str, mut sent: Value, now: i64) -> Result<()> {
    sent["at"] = now.into();
    Ok(records.write("sent", op_id, sent.to_string().as_bytes())?)
}

/// The op is stored, so its opened copy can go.
pub fn applied(db: &Connection, me: &Me, env: &Envelope) -> Result<()> {
    let mut records = Table {
        db,
        cipher: &me.cipher,
    };
    Ok(crypto::applied(&mut records, &context(env))?)
}
