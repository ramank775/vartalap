//! Receives one op into a database file, for the Dart tests that hold this
//! against the Dart receiver (packages/vartalap_sync/test/rust_check.dart). The
//! op is JSON on stdin; what is left for the app to do comes out.

use serde_json::{json, Value};
use vartalap_store::{Effect, Envelope, Error, Group, Opening, Result, Roster, Store};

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
    let mut store = Store::open(path.as_ref(), &user, "", [0; 32]).unwrap();
    store.read_receipts = job["read_receipts"].as_bool().unwrap();
    for asked in job["asked"].as_array().unwrap() {
        let key = (text(&asked[0]), text(&asked[1]));
        let times = (asked[2].as_i64().unwrap(), asked[3].as_i64().unwrap());
        store.asked.insert(key, times);
    }
    let now = job["now"].as_i64().unwrap();
    let group = match &job["group"] {
        Value::Null => Group::NotAsked,
        Value::Bool(_) => Group::Gone,
        group => Group::Is(roster(group)),
    };
    let answer = if let (Some(channel), Group::Is(roster)) = (job["adopt"].as_str(), &group) {
        store.adopt_group(channel, roster, now)
    } else {
        receive(&mut store, &job["env"], &group, now)
    };
    let answer = match answer {
        Ok(effects) => {
            let effects: Vec<_> = effects.iter().map(|e| format!("{e:?}")).collect();
            json!({ "effects": effects })
        }
        Err(Error::UnknownGroup(id)) => json!({ "unknown_group": id }),
        Err(why) => json!({ "error": why.to_string() }),
    };
    println!("{answer}");
}

fn receive(store: &mut Store, env: &Value, group: &Group, now: i64) -> Result<Vec<Effect>> {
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
    // these tests send payloads that are not sealed
    let as_is = |_: &_, env: &Envelope| {
        Ok(Opening::Read {
            payload: env.payload.clone(),
            retry_of: String::new(),
        })
    };
    store.receive_with(&env, group, now, as_is)
}
