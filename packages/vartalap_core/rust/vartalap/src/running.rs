//! What the running app has the core do, as JSON in and out.

use base64::{prelude::BASE64_STANDARD, Engine};
use courier::wire::{Ack, AckOutcome};
use courier::{Answer, Given, Question};
use serde_json::{json, Value};
use uuid::Uuid;

use crate::Store;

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
/// `typing` has an `op`, a `channel` and its `payload` (base64). Back comes the
/// `sealed` one, or null if it is not to go.
pub fn ask(store: &mut Store, ask: &Value) -> Result<Value, String> {
    if let Some(turn) = ask.get("turn") {
        return take_turn(store, turn);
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
