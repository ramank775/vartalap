//! A push that finds the app closed, start to finish: fetch what the server
//! has, have it stored, tell its senders, and say what to show.
//!
//! What this cannot do, and any fault, is for the app to go on with
//! ([`End::App`]): whatever was stored here it finds stored, and the rest as if
//! this had never run.

use std::collections::BTreeSet;

use base64::{prelude::BASE64_STANDARD, Engine};
use prost::Message;
use rusqlite::Connection;
use serde_json::{json, Value};

use crate::crypto::Bundle;
use crate::outbox::Asked;
use crate::wire::PendingPage;
use crate::{App, Envelope, Error, Store};

pub struct Answer {
    pub status: u16,
    pub body: Vec<u8>,
}

/// What an [`App`] does of a wake.
pub trait Wakes: App {
    /// The notifications, as the platform is told to draw them.
    type Shown;

    /// A wake begins: no app runs that could do what an effect asks, so an op
    /// that leaves something only it can do is [`Error::NeedsApp`].
    fn begin(&mut self);

    /// This op was received, or had been before: a wake that was killed may have
    /// stored it and told no one.
    fn came(&mut self, env: &Envelope, effects: Vec<Self::Effect>);

    /// All that came is stored: queue what its senders are told. For the log,
    /// a line for each.
    fn tell(&mut self, db: &mut Connection, me: &str, now: i64) -> crate::Result<Vec<String>>;

    /// What to ask the server before anything is shown: the paths of its GETs.
    fn wants(&mut self) -> Vec<String>;

    /// Its answer to one of [`Wakes::wants`] or to an [`Error::Ask`]. An error
    /// for an answer the wake cannot go on with.
    fn answer(
        &mut self,
        db: &mut Connection,
        me: &str,
        path: &str,
        answer: &Answer,
        now: i64,
    ) -> Result<()>;

    /// What to show, [pulled] ops having come.
    fn show(
        &mut self,
        db: &mut Connection,
        me: &str,
        pulled: usize,
        now: i64,
    ) -> crate::Result<Self::Shown>;
}

/// The phone, as a wake needs it.
pub trait Host<S> {
    /// ms since 1970.
    fn now(&self) -> i64;
    /// Asks our server's API. None: no answer.
    fn get(&mut self, path: &str) -> Option<Answer>;
    /// The same, with JSON.
    fn post(&mut self, path: &str, body: &str) -> Option<Answer>;
    /// Posts the notifications, without waiting for them.
    fn show(&mut self, shown: &S);
    /// A line for the tester log, worded as the app's: scripts/tick_times.py
    /// reads both.
    fn log(&mut self, line: &str);
    fn wait(&mut self, ms: i64);
}

#[derive(Debug, PartialEq)]
pub enum End {
    Done,
    /// The app has to go on from here, and why.
    App(String),
    /// All is stored, but not all sent, and why: try again later.
    Later(String),
}

/// The socket's frames over https (§5.11).
const OPS: &str = "/wss/ops";

/// How long to keep trying to send. Google gives a wake about 10 s, and the
/// app may need the rest of it.
const SEND_MS: i64 = 5000;

/// The next try is worth waiting for if it comes within this.
const SOON_MS: i64 = 3000;

pub fn run<A: Wakes>(store: &mut Store<A>, host: &mut impl Host<A::Shown>) -> End {
    store.app.begin();
    let mut wake = Wake { store, host };
    // its receipts first, whatever happened: the app will not see these
    // messages as new, so it would send none
    let pulled = wake.pull();
    let told = wake.tell();
    let ended = pulled.and_then(|pulled| {
        told?;
        let wants = wake.store.app.wants();
        if wants.is_empty() {
            wake.show(pulled)?;
            send(wake.store, wake.host)
        } else {
            // the senders do not wait for it
            let sent = send(wake.store, wake.host);
            wake.ask(wants)?;
            wake.show(pulled)?;
            sent
        }
    });
    match ended {
        Ok(None) => End::Done,
        Ok(Some(why)) => End::Later(why),
        Err(why) => End::App(why.0),
    }
}

/// Why the app has to go on.
#[derive(Debug)]
pub struct Why(pub String);

impl From<Error> for Why {
    fn from(why: Error) -> Why {
        Why(why.to_string())
    }
}

pub type Result<T> = std::result::Result<T, Why>;

struct Wake<'a, A: App, H> {
    store: &'a mut Store<A>,
    host: &'a mut H,
}

impl<A: Wakes, H: Host<A::Shown>> Wake<'_, A, H> {
    /// §10.6: page after page from the pointer on. How many ops came.
    fn pull(&mut self) -> Result<usize> {
        let from = self.store.pointer()?;
        let mut pulled = 0;
        loop {
            let since = self.store.pointer()?;
            let asked = self.host.now();
            let answer = self.get(&format!("/v3.0/sync/pending?since={since}"))?;
            let took = self.host.now() - asked;
            self.host.log(&format!("Sync: answered after {took} ms"));
            if answer.status != 200 {
                return Err(Why(format!("the fetch answered {}", answer.status)));
            }
            let page = PendingPage::decode(&answer.body[..]);
            let page = page.map_err(|_| Why("the fetch made no sense".into()))?;
            pulled += page.envelopes.len();
            let mut newest = since;
            for env in page.envelopes {
                newest = newest.max(env.server_timestamp_ms as i64);
                if let Some(env) = Envelope::from_wire(env) {
                    self.receive(&env)?;
                }
            }
            if newest > since {
                self.store.move_pointer(newest)?;
            }
            // a page that moved nothing would come again and again
            if !page.more || newest <= since {
                break;
            }
        }
        let to = self.store.pointer()?;
        self.host.log(&format!(
            "Sync: pulled {pulled} frames, pointer {from} -> {to}"
        ));
        Ok(pulled)
    }

    fn receive(&mut self, env: &Envelope) -> Result<()> {
        let now = self.host.now();
        let mut asked = BTreeSet::new();
        let effects = loop {
            match self.store.receive(env, now) {
                // the same again would be for ever
                Err(Error::Ask(path)) if asked.insert(path.clone()) => {
                    let answer = self.get(&path)?;
                    self.answer(&path, &answer)?;
                }
                other => break other?,
            }
        };
        self.store.app.came(env, effects);
        Ok(())
    }

    fn get(&mut self, path: &str) -> Result<Answer> {
        self.host.get(path).ok_or(Why("no answer".into()))
    }

    fn answer(&mut self, path: &str, answer: &Answer) -> Result<()> {
        let now = self.host.now();
        let store = &mut *self.store;
        store
            .app
            .answer(&mut store.db, &store.me.user, path, answer, now)
    }

    fn tell(&mut self) -> Result<()> {
        let now = self.host.now();
        for line in self.store.with(|app, db, me| app.tell(db, me, now))? {
            self.host.log(&line);
        }
        Ok(())
    }

    /// Whatever is not answered is done without.
    fn ask(&mut self, paths: Vec<String>) -> Result<()> {
        for path in paths {
            if let Some(answer) = self.host.get(&path) {
                self.answer(&path, &answer)?;
            }
        }
        Ok(())
    }

    fn show(&mut self, pulled: usize) -> Result<()> {
        let now = self.host.now();
        let shown = self
            .store
            .with(|app, db, me| app.show(db, me, pulled, now))?;
        self.host.show(&shown);
        Ok(())
    }
}

/// Everything that is due, the receipts and what else waits. Some: why part of
/// it has to go later. An error: part of it only the app can send.
pub fn send<A: App, S>(store: &mut Store<A>, host: &mut impl Host<S>) -> Result<Option<String>> {
    let until = host.now() + SEND_MS;
    store.begin_sending();
    loop {
        while let Some(batch) = store.next_batch(host.now())? {
            // a long queue, or a server that says "later" at once
            if host.now() >= until {
                store.unanswered(&batch, host.now())?;
                return Ok(Some("no time for all of it".into()));
            }
            for op in &batch.ops {
                host.log(&format!("SyncScheduler: sent op={op}"));
            }
            let body = json!({ "frame": BASE64_STANDARD.encode(&batch.frame) });
            let answer = host.post(OPS, &body.to_string());
            let now = host.now();
            let status = answer.as_ref().map(|answer| answer.status);
            let reply = answer.filter(|answer| answer.status == 200);
            let reply = reply.and_then(|answer| frame_of(&answer.body));
            if let Some(reply) = reply {
                for (op, at) in store.answered(&batch, &reply, now)? {
                    host.log(&format!("SyncScheduler: ack op={op} ok at {at}"));
                }
                continue;
            }
            store.unanswered(&batch, now)?;
            if let Some(status @ 400..=499) = status {
                // signed out, or this build is refused: not for us to say
                return Err(Why(format!("sending answered {status}")));
            }
        }
        let wanted = store.wanted();
        if !wanted.is_empty() {
            for user in wanted {
                if host.now() >= until {
                    return Ok(Some("no time for all the keys".into()));
                }
                ask_keys(store, host, &user)?;
            }
            continue;
        }
        let now = host.now();
        match store.unsent()? {
            None => return Ok(None),
            Some(at) if at > now && at <= now + SOON_MS && at < until => {
                host.wait(at - now);
            }
            Some(at) if at > now => return Ok(Some("something goes later".into())),
            // due, and not in a batch
            Some(_) => return Err(Why("something is still to be sent".into())),
        }
    }
}

/// Has the server give [user]'s keys, to start a session with their phone
/// (AUTH_CONTRACT §17).
fn ask_keys<A: App, S>(store: &mut Store<A>, host: &mut impl Host<S>, user: &str) -> Result<()> {
    let path = format!("/v3.0/keys/{user}");
    let json = |answer: Option<Answer>| match answer {
        Some(Answer { status: 200, body }) => Ok(serde_json::from_slice::<Value>(&body).ok()),
        Some(Answer {
            status: status @ (401 | 426),
            ..
        }) => Err(Why(format!("the keys answered {status}"))),
        _ => Ok(None),
    };
    let Some(theirs) = json(host.get(&path))? else {
        store.no_keys(user, Asked::NoAnswer);
        return Ok(());
    };
    // ponytail: one phone per account, so its first device is the one
    let Some(device) = theirs["devices"].as_array().and_then(|all| all.first()) else {
        store.no_keys(user, Asked::HasNone);
        return Ok(());
    };
    let which = json!({ "deviceId": device["deviceId"], "generation": device["generation"] });
    let claim = json(host.post(&format!("{path}/claim"), &which.to_string()))?;
    let claimed = claim.filter(|claim| claim["deviceId"] == which["deviceId"]);
    let keys = claimed.and_then(|claim| {
        let device = claim["deviceId"].as_str()?.to_string();
        Some((device, bundle(&claim)?))
    });
    match keys {
        Some((device, keys)) => store.start_session(user, &device, &keys, host.now())?,
        None => store.no_keys(user, Asked::NoAnswer),
    }
    Ok(())
}

fn bundle(claim: &Value) -> Option<Bundle> {
    let key = |of: &Value, name: &str| BASE64_STANDARD.decode(of[name].as_str()?).ok();
    let id = |of: &Value, name: &str| of[name].as_u64()?.try_into().ok();
    let (signed, one_time) = (&claim["signedPreKey"], &claim["preKey"]);
    Some(Bundle {
        registration_id: id(claim, "registrationId")?,
        identity: key(claim, "identityKey")?,
        signed_pre_key_id: id(signed, "id")?,
        signed_pre_key: key(signed, "publicKey")?,
        signature: key(signed, "signature")?,
        pre_key: match one_time {
            Value::Null => None,
            one => Some((id(one, "id")?, key(one, "publicKey")?)),
        },
        quantum: None,
    })
}

/// The `WsEnvelope` in an answer to `POST /wss/ops`.
fn frame_of(body: &[u8]) -> Option<Vec<u8>> {
    let json: Value = serde_json::from_slice(body).ok()?;
    BASE64_STANDARD.decode(json["frame"].as_str()?).ok()
}
