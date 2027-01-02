//! The encryption's part in receiving: opening an op, asking for one that does
//! not open, and sending one of ours again. The Dart `MessageCrypto`.

use base64::{prelude::BASE64_STANDARD, Engine};
use rusqlite::Connection;
use serde_json::Value;
use uuid::Uuid;
use vartalap_crypto::{self as crypto, Context, Records, Version};

use crate::envelope::{dm_channel, is_dm};
use crate::outbox::{self, Op};
use crate::receive::{Opened, Opening};
use crate::{App, Envelope, Error, Keys, Me, Result};

/// How an op that asks for another again starts (decision 188): its id follows
/// (16 bytes) and, if that went to a group, the group's. Not encrypted: it holds
/// only ids, and the session it would be sealed on may be the broken one.
const RESEND_REQUEST: [u8; 3] = [0x45, 2, 5];

/// How often an op is sent again at most, each time for the one before it.
const TIMES: i64 = 4;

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

pub fn open<A: App>(app: &A, db: &Connection, me: &Me, env: &Envelope, now: i64) -> Result<Opened> {
    let mut records = Keys {
        db,
        cipher: &me.cipher,
    };
    if let Some(asked) = env.payload.strip_prefix(&RESEND_REQUEST) {
        send_again(app, &mut records, &me.user, env, asked, now)?;
        return Ok(Opening::Taken.into());
    }
    // what a failed try has written goes; the rest of the transaction stays
    db.execute_batch("SAVEPOINT opening")?;
    match crypto::open(&mut records, &me.device, &context(env), &env.payload) {
        Ok(opened) => {
            db.execute_batch("RELEASE opening")?;
            let can_move = app.takes_quantum(&opened.payload)
                && crypto::takes_quantum(&records)?
                && crypto::could_move(&records, &env.sender_user, &env.sender_device)?;
            Ok(Opened {
                new_identity: opened.identity_changed,
                can_move,
                what: if opened.payload.is_empty() {
                    Opening::Taken
                } else {
                    Opening::Read {
                        payload: opened.payload,
                        retry_of: opened.retry_of,
                    }
                },
            })
        }
        Err(why @ crypto::Error::Storage(_)) => Err(Error::Crypto(why)),
        Err(why) => {
            db.execute_batch("ROLLBACK TO opening; RELEASE opening")?;
            Ok(Opening::Never(why.to_string()).into())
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
    outbox::queue(db, me, op, now)?;
    Ok(())
}

/// [env]'s sender could not open one of ours: once more, sealed afresh for the
/// phone they have now, under a new op id that names the old.
fn send_again<A: App>(
    app: &A,
    records: &mut Keys,
    me: &str,
    env: &Envelope,
    asked: &[u8],
    now: i64,
) -> Result<()> {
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
        Some(group) if app.members(records.db, group)?.contains(&env.sender_user) => group,
        None if is_dm(&env.channel_id) => &env.channel_id,
        _ => return Ok(()),
    };
    let Some(sent) = take_sent(records, &op_id, now)? else {
        return Ok(());
    };
    let Sent {
        op_id,
        at,
        op: sent,
    } = sent;
    if sent["ch"] != **channel {
        return Ok(());
    }
    let (user, device) = (&env.sender_user, &env.sender_device);
    crypto::reset_session(records, user, device, at, now)?;
    if let Some(group) = &group {
        for version in [Version::Old, Version::New] {
            forget_holder(records, version, group, &env.sender_user)?;
        }
    }
    let payload = BASE64_STANDARD.decode(sent["payload"].as_str().unwrap_or_default());
    let op = Op {
        channel,
        peer: sent["peer"].as_str(),
        payload: payload.map_err(|_| damaged("sent"))?,
        kind: sent["kind"].as_str().unwrap_or("chat_payload"),
        retry_of: Some(&op_id),
    };
    outbox::queue(records.db, me, op, now)?;
    Ok(())
}

fn damaged(what: &str) -> Error {
    Error::Crypto(crypto::Error::Storage(format!("damaged record in {what}")))
}

/// What was asked for again, and is to be sent.
struct Sent {
    /// The op it went out as the first time.
    op_id: String,
    /// When the one asked for went out: that first one, or one sent again for it.
    at: i64,
    op: Value,
}

/// What we sent as [op_id], if it is still kept, not timed out (decision 222),
/// and was not sent again for this one before.
fn take_sent(records: &mut Keys, op_id: &str, now: i64) -> Result<Option<Sent>> {
    let read = |records: &Keys, id: &str| -> Result<Option<Value>> {
        let sent = records.read("sent", id)?;
        let sent = sent.map(|sent| serde_json::from_slice(&sent)).transpose();
        sent.map_err(|_| damaged("sent"))
    };
    let Some(mut asked) = read(records, op_id)?.filter(|asked| asked["resent"] != true) else {
        return Ok(None);
    };
    asked["resent"] = true.into();
    records.write("sent", op_id, asked.to_string().as_bytes())?;
    let at = asked["at"].as_i64().unwrap_or(now);
    let first = asked["of"].as_str().unwrap_or(op_id).to_string();
    let Some(mut op) = read(records, &first)? else {
        return Ok(None);
    };
    let times = op["times"].as_i64().unwrap_or(0) + 1;
    if expired(&op, now) || times > TIMES {
        return Ok(None);
    }
    op["times"] = times.into();
    records.write("sent", &first, op.to_string().as_bytes())?;
    Ok(Some(Sent {
        op_id: first,
        at,
        op,
    }))
}

fn expired(sent: &Value, now: i64) -> bool {
    match (sent["at"].as_i64(), sent["ttl"].as_i64()) {
        (Some(at), Some(ttl)) => at + ttl * 1000 <= now,
        _ => false,
    }
}

/// The ops we sent before [cutoff], or that have timed out.
pub fn stale(records: &Keys, cutoff: i64, now: i64) -> Result<Vec<String>> {
    let mut all = records
        .db
        .prepare("SELECT record_key FROM e2ee_records WHERE namespace = 'sent'")?;
    let all = all.query_map([], |row| row.get(0))?;
    let mut stale = vec![];
    for op in all {
        let op: String = op?;
        let sent = records.read("sent", &op)?.unwrap_or_default();
        // one that makes no sense could not be sent again either
        let sent: Value = serde_json::from_slice(&sent).unwrap_or_default();
        if sent["at"].as_i64().is_none_or(|at| at < cutoff) || expired(&sent, now) {
            stale.push(op);
        }
    }
    Ok(stale)
}

/// A group has a key for each version, and not everyone has both.
fn holders_of(version: Version) -> &'static str {
    match version {
        Version::Old => "group_key_holders",
        Version::New => "group_key_holders_new",
    }
}

/// Who has our key for [group]; none if it was never sent to.
pub fn holders(records: &Keys, version: Version, group: &str) -> Result<Option<Vec<String>>> {
    let holders = records.read(holders_of(version), group)?;
    let holders = holders
        .map(|json| serde_json::from_slice(&json))
        .transpose();
    holders.map_err(|_| damaged("group_key_holders"))
}

pub fn set_holders(
    records: &mut Keys,
    version: Version,
    group: &str,
    holders: Vec<String>,
) -> Result<()> {
    let holders = Value::from(holders).to_string();
    Ok(records.write(holders_of(version), group, holders.as_bytes())?)
}

/// [member] has our key for [group].
pub fn add_holder(records: &mut Keys, version: Version, group: &str, member: &str) -> Result<()> {
    let mut held = holders(records, version, group)?.unwrap_or_default();
    if !held.iter().any(|holder| holder == member) {
        held.push(member.into());
        held.sort();
        set_holders(records, version, group, held)?;
    }
    Ok(())
}

/// [member] gets our key for [group] again with the next message to it.
fn forget_holder(records: &mut Keys, version: Version, group: &str, member: &str) -> Result<()> {
    let Some(mut held) = holders(records, version, group)? else {
        return Ok(());
    };
    held.retain(|holder| holder != member);
    set_holders(records, version, group, held)
}

/// Keeps what we send as [op_id] for 30 days, in case it must be sent again: the
/// op, or of one that is sent again the first, as `of`.
pub fn remember_sent(records: &mut Keys, op_id: &str, mut sent: Value, now: i64) -> Result<()> {
    sent["at"] = now.into();
    Ok(records.write("sent", op_id, sent.to_string().as_bytes())?)
}

/// The op is stored, so its opened copy can go.
pub fn applied(db: &Connection, me: &Me, env: &Envelope) -> Result<()> {
    let mut records = Keys {
        db,
        cipher: &me.cipher,
    };
    Ok(crypto::applied(&mut records, &context(env))?)
}
