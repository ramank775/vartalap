//! What the running app has the core do, as JSON in and out.

use base64::{prelude::BASE64_STANDARD, Engine};
use courier::crypto::OnceKey;
use courier::wake::Wakes;
use courier::wire::{Ack, AckOutcome};
use courier::{Answer, Envelope, Error, Given, Question};
use serde_json::{json, Value};
use uuid::Uuid;

use crate::{adopt_group, Effect, Roster, Store};

/// `turn` ([`courier::Store::turn`]) has:
/// - `now`, and `online`;
/// - `acks`, each `[op, "ok", server time]`, `[op, "later", ms or null, why]`,
///   `[op, "never", why]` or `[op, "auth"]`;
/// - `answers`: the `questions` of turns before, each with its `status` and
///   `answer` (base64), or without.
///
/// What comes back: `frame` (base64) with the `ops` in it, or null; `questions`,
/// each a `path` and the `body` of a POST or null; `signedOut`, `next`,
/// `changed`, `log`.
///
/// `receive` is an op from the server, its ids in text and its `payload` in
/// base64, with `now` and `readReceipts` ([`courier::Store::receive`]). Back come
/// the `effects` ([`effect`]), `changed`, `log`, and whether a `turn` is due
/// though nothing was queued; or `ask`, a path: the same
/// again with the server's `answer` to that, as in `answers`.
///
/// `adopt`, a `channel` and its `group` as the server lists it, and `now`: the
/// same comes back.
///
/// `keys`, with `now`: this phone's own, made or renewed first if need be, as the
/// `upload` that `PUT /v3.0/keys/me` takes; with `more`, further ones for a single
/// use. `safetyNumber`, a user: the `number` to compare with them, or null.
/// `forgetSent` has `before` and `now` ([`courier::Store::forget_sent`]).
///
/// `typing` has an `op`, a `channel` and its `payload` (base64). Back comes the
/// `sealed` one, or null if it is not to go.
pub fn ask(store: &mut Store, ask: &Value) -> Result<Value, String> {
    if let Some(turn) = ask.get("turn") {
        return take_turn(store, turn);
    }
    if let Some(op) = ask.get("receive") {
        return receive(store, op);
    }
    if let Some(of) = ask.get("adopt") {
        let channel = of["channel"].as_str().ok_or("no channel")?;
        let group = Roster::from_json(&of["group"]).ok_or("not a group")?;
        let now = of["now"].as_i64().ok_or("no now")?;
        let effects = store.with(|_, db, me| adopt_group(db, me, channel, &group, now));
        return Ok(told(store, effects.map_err(|why| why.to_string())?));
    }
    if let Some(of) = ask.get("keys") {
        return keys(store, of);
    }
    if let Some(user) = ask["safetyNumber"].as_str() {
        let number = store.safety_number(user).map_err(|why| why.to_string())?;
        return Ok(json!({ "number": number }));
    }
    if let Some(of) = ask.get("forgetSent") {
        let time = |name: &str| of[name].as_i64().ok_or(format!("no {name}"));
        let done = store.forget_sent(time("before")?, time("now")?);
        return done.map(|()| json!({})).map_err(|why| why.to_string());
    }
    let Some(typing) = ask.get("typing") else {
        return Err("not something the core does".into());
    };
    let text = |name: &str| typing[name].as_str().ok_or(format!("no {name}"));
    let payload = bytes(&typing["payload"]).ok_or("no payload")?;
    let sealed = store
        .seal_passing(text("op")?, text("channel")?, &payload)
        .map_err(|why| why.to_string())?;
    Ok(json!({ "sealed": sealed.map(|sealed| BASE64_STANDARD.encode(sealed)) }))
}

fn keys(store: &mut Store, of: &Value) -> Result<Value, String> {
    let now = of["now"].as_i64().ok_or("no now")?;
    let (ours, once) = store
        .own_keys(now, of["more"] == true)
        .map_err(|why| why.to_string())?;
    let base64 = |bytes: &[u8]| BASE64_STANDARD.encode(bytes);
    let key = |(id, key): &OnceKey| json!({ "id": id, "publicKey": base64(key) });
    Ok(json!({ "upload": {
        "identityKey": base64(&ours.identity),
        "registrationId": ours.registration_id,
        "signedPreKey": {
            "id": ours.signed_pre_key_id,
            "publicKey": base64(&ours.signed_pre_key),
            "signature": base64(&ours.signature),
        },
        "preKeys": once.iter().map(key).collect::<Vec<_>>(),
        "quantumPreKey": ours.quantum.map(|quantum| json!({
            "id": quantum.id,
            "publicKey": base64(&quantum.key),
            "signature": base64(&quantum.signature),
        })),
    }}))
}

fn receive(store: &mut Store, op: &Value) -> Result<Value, String> {
    let text = |name: &str| op[name].as_str().unwrap_or_default().to_string();
    let number = |name: &str| op[name].as_u64().unwrap_or(0) as u32;
    let env = Envelope {
        op_id: text("op"),
        channel_id: text("channel"),
        sender_user: text("user"),
        sender_device: text("device"),
        peer: text("peer"),
        payload: bytes(&op["payload"]).ok_or("no payload")?,
        ephemeral: op["ephemeral"] == true,
        ttl_sec: number("ttl"),
        flags: number("flags"),
        server_ms: op["at"].as_i64().unwrap_or(0),
    };
    let now = op["now"].as_i64().ok_or("no now")?;
    store.app.read_receipts = op["readReceipts"] != false;
    if let Some((asked, Some(said))) = answer(&op["answer"]) {
        store
            .with(|app, db, me| Ok(app.answer(db, me, &asked.path, &said, now)))
            .map_err(|why| why.to_string())?
            .map_err(|why| why.0)?;
    }
    let received = store.receive(&env, now);
    // asked for anew each time: we may be let in later
    store.app.groups.clear();
    match received {
        Ok(effects) => Ok(told(store, effects)),
        Err(Error::Ask(path)) => Ok(json!({ "ask": path })),
        Err(why) => Err(why.to_string()),
    }
}

fn told(store: &mut Store, effects: Vec<Effect>) -> Value {
    let effects: Vec<_> = effects.iter().filter_map(effect).collect();
    json!({
        "effects": effects, "changed": store.take_changed(), "log": store.take_log(),
        "turn": store.is_waiting(),
    })
}

/// What the app has to do, its name first. None: nothing, as yet.
fn effect(effect: &Effect) -> Option<Value> {
    Some(match effect {
        Effect::New { channel } => json!(["new", channel]),
        Effect::Media { channel, message } => json!(["media", channel, message]),
        Effect::Unnamed { user } => json!(["unnamed", user]),
        Effect::Typing {
            channel,
            user,
            on,
            at_ms,
        } => json!(["typing", channel, user, on, at_ms]),
        Effect::LiveLocation { payload } => json!(["live", BASE64_STANDARD.encode(payload)]),
        Effect::ContactJoined { user } => json!(["joined", user]),
        Effect::AskOwn {
            channel,
            peer,
            since_ms,
            up_to_ms,
        } => json!(["askOwn", channel, peer, since_ms, up_to_ms]),
        Effect::SendBack {
            channel,
            peer,
            since_ms,
            up_to_ms,
        } => json!(["sendBack", channel, peer, since_ms, up_to_ms]),
        // their chats say so already
        Effect::NewIdentity { .. } => return None,
    })
}

fn take_turn(store: &mut Store, turn: &Value) -> Result<Value, String> {
    let list = |name: &str| turn[name].as_array().map(Vec::as_slice).unwrap_or_default();
    let given = Given {
        acks: list("acks").iter().filter_map(ack).collect(),
        answers: list("answers").iter().filter_map(answer).collect(),
        online: turn["online"] == true,
    };
    let now = turn["now"].as_i64().ok_or("no now")?;
    let turn = store.turn(given, now).map_err(|why| why.to_string())?;
    let (frame, ops) = match turn.batch {
        Some(batch) => (Some(BASE64_STANDARD.encode(batch.frame)), batch.ops),
        None => (None, vec![]),
    };
    let questions: Vec<_> = turn
        .questions
        .iter()
        .map(|asked| json!({ "path": asked.path, "body": asked.body }))
        .collect();
    Ok(json!({
        "frame": frame, "ops": ops, "questions": questions,
        "signedOut": turn.signed_out, "next": turn.next,
        "changed": turn.changed, "log": turn.log,
    }))
}

fn bytes(base64: &Value) -> Option<Vec<u8>> {
    BASE64_STANDARD.decode(base64.as_str()?).ok()
}

fn ack(said: &Value) -> Option<Ack> {
    let id = Uuid::parse_str(said[0].as_str()?).ok()?;
    let why = |of: &Value| of.as_str().unwrap_or_default().to_string();
    let mut ack = Ack {
        op_id: id.as_bytes().to_vec(),
        ..Default::default()
    };
    let outcome = match said[1].as_str()? {
        "ok" => {
            ack.server_timestamp_ms = said[2].as_u64().unwrap_or(0);
            AckOutcome::AckSuccess
        }
        "later" => {
            ack.reason = why(&said[3]);
            // on the wire 0 is "not said"; here it is at once
            ack.retry_after_ms = said[2].as_u64().map_or(0, |ms| ms.max(1)) as _;
            AckOutcome::AckTransient
        }
        "never" => {
            ack.reason = why(&said[2]);
            AckOutcome::AckPermanent
        }
        _ => AckOutcome::AckAuthFailure,
    };
    ack.outcome = outcome.into();
    Some(ack)
}

fn answer(said: &Value) -> Option<(Question, Option<Answer>)> {
    let question = Question {
        path: said["path"].as_str()?.into(),
        body: said["body"].as_str().map(Into::into),
    };
    let status = said["status"].as_u64().and_then(|s| s.try_into().ok());
    let answer = status.map(|status| Answer {
        status,
        body: bytes(&said["answer"]).unwrap_or_default(),
    });
    Some((question, answer))
}
