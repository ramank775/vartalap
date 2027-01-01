//! Receives one op into a database file, for the Dart tests that hold this
//! against the Dart receiver (packages/vartalap_sync/test/rust_check.dart). The
//! op is JSON on stdin; what is left for the app to do comes out.

use courier::{Envelope, Error, Opening, Result};
use serde_json::{json, Value};
use vartalap_core::{adopt_group, queue_receipts, Effect, Group, Roster, Store, Vartalap};

fn text(value: &Value) -> String {
    value.as_str().unwrap_or_default().into()
}

fn bytes(value: &Value) -> Vec<u8> {
    let bytes = value.as_array().unwrap().iter();
    bytes.map(|b| b.as_u64().unwrap() as u8).collect()
}

fn roster(value: &Value) -> Roster {
    let roles = value["roles"].as_object().unwrap().iter();
    Roster {
        name: value["name"].as_str().map(Into::into),
        avatar_url: value["avatar_url"].as_str().map(Into::into),
        roles: roles
            .map(|(user, role)| (user.clone(), text(role)))
            .collect(),
        created_ms: value["created_at"].as_i64().unwrap(),
    }
}

fn main() {
    let job: Value = serde_json::from_reader(std::io::stdin()).unwrap();
    let user = text(&job["user"]);
    let path = text(&job["db"]);
    let key = match &job["key"] {
        Value::Null => [0; 32],
        key => bytes(key).try_into().unwrap(),
    };
    let mut app = Vartalap {
        read_receipts: job["read_receipts"].as_bool().unwrap(),
        ..Default::default()
    };
    for asked in job["asked"].as_array().unwrap() {
        let key = (text(&asked[0]), text(&asked[1]));
        let times = (asked[2].as_i64().unwrap(), asked[3].as_i64().unwrap());
        app.asked.insert(key, times);
    }
    let now = job["now"].as_i64().unwrap();
    // what the server says of any group that is asked about
    let group = match &job["group"] {
        Value::Null => None,
        Value::Bool(_) => Some(Group::Gone),
        group => Some(Group::Is(roster(group))),
    };
    let sealed = !job["key"].is_null();
    let mut store = Store::open(path.as_ref(), &user, &text(&job["device"]), key, app).unwrap();
    let answer = if let Some(channel) = job["receipts"].as_str() {
        let read = job["read"].as_bool().unwrap();
        let queued =
            store.with(|app, db, me| queue_receipts(db, me, app.read_receipts, channel, read, now));
        queued.map(|_| vec![])
    } else if let (Some(channel), Some(Group::Is(roster))) = (job["adopt"].as_str(), &group) {
        store.with(|_, db, me| adopt_group(db, me, channel, roster, now))
    } else {
        match (receive(&mut store, &job["env"], now, sealed), group) {
            (Err(Error::Ask(path)), Some(group)) => {
                let id = path.rsplit('/').next().unwrap();
                store.app.groups.insert(id.into(), group);
                receive(&mut store, &job["env"], now, sealed)
            }
            (answer, _) => answer,
        }
    };
    let answer = match answer {
        Ok(effects) => {
            let effects: Vec<_> = effects.iter().map(|e| format!("{e:?}")).collect();
            json!({ "effects": effects })
        }
        Err(Error::Ask(path)) => json!({ "unknown_group": path.rsplit('/').next() }),
        Err(why) => json!({ "error": why.to_string() }),
    };
    println!("{answer}");
}

fn receive(store: &mut Store, env: &Value, now: i64, sealed: bool) -> Result<Vec<Effect>> {
    let env = Envelope {
        op_id: text(&env["op"]),
        channel_id: text(&env["channel"]),
        sender_user: text(&env["user"]),
        sender_device: text(&env["device"]),
        peer: text(&env["peer"]),
        payload: bytes(&env["payload"]),
        ephemeral: env["ephemeral"].as_bool().unwrap(),
        ttl_sec: env["ttl"].as_u64().unwrap() as u32,
        flags: env["flags"].as_u64().unwrap() as u32,
        server_ms: env["at"].as_i64().unwrap(),
    };
    if sealed {
        return store.receive(&env, now);
    }
    // the other tests send payloads that are not sealed
    let as_is = |_: &_, _: &_, env: &Envelope| {
        Ok(Opening::Read {
            payload: env.payload.clone(),
            retry_of: String::new(),
        })
    };
    store.receive_with(&env, now, as_is)
}
