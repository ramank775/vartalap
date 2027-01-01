//! Another app on the core: a tally people keep together. A message is four
//! bytes, how much to add. It has no chats, no receipts and a table of its own,
//! and is here to show that the core needs none of Vartalap's.

use std::collections::{BTreeMap, HashMap};
use std::path::{Path, PathBuf};

use base64::{prelude::BASE64_STANDARD, Engine};
use courier::rusqlite::{params, Connection};
use courier::wake::{run, Answer, End, Host, Wakes};
use courier::wire::{self, ws_envelope::Body};
use courier::{crypto, dm_channel, queue, App, Cx, Envelope, Error, Marks, Op, Result, Store};
use prost::Message;
use uuid::Uuid;

const FAMILY: &str = "0190aaaa-bbbb-7ccc-8ddd-eeeeffff0001";

#[derive(Default)]
struct Tally {
    /// Its disk is full.
    full: bool,
    /// How many came in a wake.
    came: usize,
}

impl App for Tally {
    /// Who added something.
    type Effect = String;
    const SCHEMA: i64 = 3;

    fn received(&mut self, cx: &mut Cx<String>, payload: &[u8], _retry_of: &str) -> Result<()> {
        let add = i32::from_le_bytes(payload.try_into().unwrap());
        cx.db.execute(
            "UPDATE tally SET total = total + ? WHERE who = 'all'",
            [add],
        )?;
        if self.full {
            return Err(Error::NeedsApp);
        }
        cx.effects.push(cx.env.sender_user.clone());
        cx.mark_seen(&cx.env.channel_id)
    }

    fn unopened(&mut self, cx: &mut Cx<String>) -> Result<bool> {
        cx.mark_seen(&cx.env.channel_id)?;
        Ok(true)
    }

    fn server_event(&mut self, _cx: &mut Cx<String>, _event: &[u8]) -> Result<()> {
        Ok(())
    }

    fn knows_group(&mut self, cx: &mut Cx<String>) -> Result<bool> {
        Ok(cx.env.channel_id == FAMILY)
    }

    fn members(&self, _db: &Connection, _group: &str) -> Result<Vec<String>> {
        Ok(["0a11ce001", "0b0b00002", "0ca201003"]
            .map(String::from)
            .into())
    }

    fn peer(&self, _db: &Connection, _me: &str, _channel: &str) -> Result<Option<String>> {
        Ok(None) // each op names its own
    }

    fn marks(&self, _kind: &str, _payload: &[u8]) -> Marks {
        Marks::default()
    }
}

impl Wakes for Tally {
    /// What the notification says.
    type Shown = String;

    fn begin(&mut self) {
        self.came = 0;
    }
    fn came(&mut self, _env: &Envelope, effects: Vec<String>) {
        self.came += effects.len();
    }
    fn tell(&mut self, _db: &mut Connection, _me: &str, _now: i64) -> Result<Vec<String>> {
        Ok(vec![])
    }
    fn wants(&mut self) -> Vec<String> {
        vec![]
    }
    fn answer(
        &mut self,
        _db: &mut Connection,
        _me: &str,
        _path: &str,
        _answer: &Answer,
        _now: i64,
    ) -> courier::wake::Result<()> {
        Ok(())
    }
    fn show(&mut self, db: &mut Connection, _: &str, pulled: usize, _: i64) -> Result<String> {
        let total: i64 = db.query_row("SELECT total FROM tally", [], |row| row.get(0))?;
        Ok(format!("{} of {pulled} counted, {total} now", self.came))
    }
}

struct Phone {
    user: &'static str,
    device: String,
    store: Store<Tally>,
    keys: crypto::Bundle,
}

impl Phone {
    fn new(dir: &Path, user: &'static str, number: u8) -> Phone {
        let path = dir.join(user);
        let db = Connection::open(&path).unwrap();
        db.execute_batch(courier::TABLES).unwrap();
        db.execute_batch(
            "CREATE TABLE tally (who TEXT, total INTEGER NOT NULL);
             INSERT INTO tally VALUES ('all', 0); PRAGMA user_version = 3;",
        )
        .unwrap();
        let device = format!("0190aaaa-0000-4000-8000-0000000000{number:02x}");
        let mut store = Store::open(&path, user, &device, [number; 32], Tally::default()).unwrap();
        let (mut keys, once) = store.own_keys(0, false).unwrap();
        keys.pre_key = once.into_iter().next();
        Phone {
            user,
            device,
            keys,
            store,
        }
    }

    /// [to]: a person, or "" for the whole family.
    fn add(&mut self, much: i32, to: &str, now: i64) {
        let queued = self.store.with(|_, db, me| {
            let channel = match to {
                "" => FAMILY.into(),
                to => dm_channel(me, to),
            };
            db.execute("UPDATE tally SET total = total + ?", [much])?;
            let op = Op {
                channel: &channel,
                peer: Some(to).filter(|to| !to.is_empty()),
                payload: much.to_le_bytes().into(),
                kind: "add",
                retry_of: None,
            };
            queue(db, me, op, now)
        });
        queued.unwrap();
    }

    fn total(&mut self) -> i64 {
        let total = |db: &mut Connection| db.query_row("SELECT total FROM tally", [], |r| r.get(0));
        self.store.with(|_, db, _| Ok(total(db)?)).unwrap()
    }
}

/// Our chat server: it stamps what comes and keeps it for whom it is for.
#[derive(Default)]
struct Server {
    at: i64,
    waiting: HashMap<String, Vec<wire::Envelope>>,
    /// Each phone's id and the keys it published.
    phones: HashMap<String, (String, crypto::Bundle)>,
}

impl Server {
    /// `POST /v3.0/keys/{user}/claim`: a key for a single use of each of their
    /// phones, which is one here.
    fn claim(&mut self, user: &str) -> Option<Answer> {
        let (device, keys) = self.phones.get_mut(user)?;
        let base64 = |bytes: &[u8]| BASE64_STANDARD.encode(bytes);
        let key = |id: u32, key: &[u8]| serde_json::json!({ "id": id, "publicKey": base64(key) });
        let signed = |(id, public, signature): (u32, &[u8], &[u8])| {
            let mut key = key(id, public);
            key["signature"] = base64(signature).into();
            key
        };
        let quantum = keys.quantum.as_ref();
        let once = keys.pre_key.take().map(|(id, once)| key(id, &once));
        let bundle = serde_json::json!({
            "deviceId": device, "generation": "1", "registrationId": keys.registration_id,
            "identityKey": base64(&keys.identity), "preKey": once,
            "signedPreKey": signed((keys.signed_pre_key_id, &keys.signed_pre_key, &keys.signature)),
            "quantumPreKey": quantum.map(|q| signed((q.id, &q.key, &q.signature))),
        });
        Some(Answer {
            status: 200,
            body: serde_json::json!({ "devices": [bundle] })
                .to_string()
                .into(),
        })
    }

    fn take(&mut self, from: &str, device: &str, frame: &[u8]) -> Vec<u8> {
        let Some(Body::Ops(batch)) = wire::WsEnvelope::decode(frame).unwrap().body else {
            panic!("no ops");
        };
        let mut acks = vec![];
        for mut env in batch.envelopes {
            self.at += 1;
            env.server_timestamp_ms = self.at as u64;
            env.sender_device_id = Uuid::parse_str(device).unwrap().as_bytes().to_vec();
            let peer: String = env.peer.iter().map(|b| format!("{b:02x}")).collect();
            let to = match &peer[..] {
                "" => vec!["0a11ce001", "0b0b00002", "0ca201003"],
                peer => vec![&peer[1..]],
            };
            for user in to.into_iter().filter(|user| *user != from) {
                let waiting = self.waiting.entry(user.into()).or_default();
                waiting.push(env.clone());
            }
            acks.push(wire::Ack {
                op_id: env.op_id,
                outcome: wire::AckOutcome::AckSuccess.into(),
                server_timestamp_ms: self.at as u64,
                ..Default::default()
            });
        }
        wire::WsEnvelope {
            r#type: wire::WsType::WsAck.into(),
            body: Some(Body::Acks(wire::AckBatch { acks })),
        }
        .encode_to_vec()
    }
}

/// A phone that is woken: the server, and what was on its screen.
struct Woken<'a> {
    user: &'static str,
    device: String,
    server: &'a mut Server,
    shown: Vec<String>,
    now: i64,
}

impl Host<String> for Woken<'_> {
    fn now(&self) -> i64 {
        self.now
    }
    fn get(&mut self, path: &str) -> Option<Answer> {
        let since: i64 = path.rsplit('=').next()?.parse().ok()?;
        let waiting = self.server.waiting.get(self.user).cloned();
        let mut envelopes = waiting.unwrap_or_default();
        envelopes.retain(|env| env.server_timestamp_ms as i64 >= since);
        let page = wire::PendingPage {
            envelopes,
            more: false,
        };
        Some(Answer {
            status: 200,
            body: page.encode_to_vec(),
        })
    }
    fn post(&mut self, path: &str, body: &str) -> Option<Answer> {
        if let Some(of) = path.strip_prefix("/v3.0/keys/") {
            return self.server.claim(of.strip_suffix("/claim")?);
        }
        let json: serde_json::Value = serde_json::from_str(body).unwrap();
        let frame = BASE64_STANDARD.decode(json["frame"].as_str()?).unwrap();
        let reply = self.server.take(self.user, &self.device, &frame);
        let reply = serde_json::json!({ "frame": BASE64_STANDARD.encode(reply) });
        Some(Answer {
            status: 200,
            body: reply.to_string().into(),
        })
    }
    fn show(&mut self, shown: &String) {
        self.shown.push(shown.clone());
    }
    fn log(&mut self, _line: &str) {}
    fn wait(&mut self, ms: i64) {
        self.now += ms;
    }
}

fn wake(phone: &mut Phone, server: &mut Server) -> (End, Vec<String>) {
    let mut woken = Woken {
        user: phone.user,
        device: phone.device.clone(),
        server,
        shown: vec![],
        now: 1_800_000_000_000,
    };
    let end = run(&mut phone.store, &mut woken);
    (end, woken.shown)
}

/// A folder of its own, gone with the test.
struct Folder(PathBuf);

impl Folder {
    fn new(name: &str) -> Folder {
        let dir = std::env::temp_dir().join(format!("courier-{name}-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        Folder(dir)
    }
}

impl Drop for Folder {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// Three phones, their keys with the server.
fn family(dir: &Path) -> (Server, [Phone; 3]) {
    let all = [
        Phone::new(dir, "0a11ce001", 1),
        Phone::new(dir, "0b0b00002", 2),
        Phone::new(dir, "0ca201003", 3),
    ];
    let mut server = Server::default();
    for phone in &all {
        let published = (phone.device.clone(), phone.keys.clone());
        server.phones.insert(phone.user.into(), published);
    }
    (server, all)
}

#[test]
fn a_tally_is_kept_on_the_core() {
    let dir = Folder::new("tally");
    let (mut server, [mut a, mut b, mut c]) = family(&dir.0);
    a.add(5, b.user, 1);
    a.add(-2, "", 2);
    assert_eq!(wake(&mut a, &mut server).0, End::Done);
    assert_eq!(
        wake(&mut b, &mut server),
        (End::Done, vec!["2 of 3 counted, 3 now".into()]),
        "the third is the key of the family's messages"
    );
    // the server gives the last one again, which counts once
    assert_eq!(wake(&mut b, &mut server).1, ["0 of 1 counted, 3 now"]);
    assert_eq!(wake(&mut c, &mut server).1, ["1 of 2 counted, -2 now"]);
    // and back, in the family
    c.add(10, "", 3);
    wake(&mut c, &mut server);
    wake(&mut a, &mut server);
    wake(&mut b, &mut server);
    let totals: BTreeMap<_, _> = [&mut a, &mut b, &mut c].map(|p| (p.user, p.total())).into();
    assert_eq!(totals.into_values().collect::<Vec<_>>(), [13, 13, 8]);
}

#[test]
fn what_the_app_cannot_keep_is_not_lost() {
    let dir = Folder::new("full");
    let (mut server, [mut a, mut b, _]) = family(&dir.0);
    a.add(5, b.user, 1);
    wake(&mut a, &mut server);
    b.store.app.full = true;
    let (end, shown) = wake(&mut b, &mut server);
    assert_eq!(end, End::App("only the app can do this".into()));
    assert_eq!((shown.len(), b.total()), (0, 0), "nothing of it is kept");
    b.store.app.full = false;
    assert_eq!(wake(&mut b, &mut server).1, ["1 of 1 counted, 5 now"]);
}

#[test]
fn one_that_is_damaged_is_asked_for_and_counted_once() {
    let dir = Folder::new("damaged");
    let (mut server, [mut a, mut b, _]) = family(&dir.0);
    a.add(1, b.user, 1);
    wake(&mut a, &mut server);
    // b answers: what comes before that has the start of the session with it, where
    // a changed byte does no harm
    b.add(0, a.user, 1);
    wake(&mut b, &mut server);
    wake(&mut a, &mut server);
    a.add(5, b.user, 2);
    wake(&mut a, &mut server);
    let last = server.waiting.get_mut(b.user).unwrap().last_mut().unwrap();
    *last.payload.last_mut().unwrap() ^= 1;
    assert_eq!(wake(&mut b, &mut server).0, End::Done);
    assert_eq!(b.total(), 1);
    // a sends it again on a new session, for which it asks for b's keys
    assert_eq!(wake(&mut a, &mut server).0, End::Done);
    wake(&mut b, &mut server);
    wake(&mut b, &mut server);
    assert_eq!(b.total(), 6);
}

#[test]
fn a_database_of_another_version_is_refused() {
    let dir = Folder::new("version");
    let phone = Phone::new(&dir.0, "0a11ce001", 1);
    let path = dir.0.join(phone.user);
    let db = Connection::open(&path).unwrap();
    db.execute("PRAGMA user_version = 4", params![]).unwrap();
    let opened = Store::open(&path, phone.user, &phone.device, [1; 32], Tally::default());
    assert!(matches!(opened, Err(Error::Schema { found: 4, known: 3 })));
}
