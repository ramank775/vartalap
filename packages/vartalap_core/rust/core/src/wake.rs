//! A push that finds the app closed, start to finish: fetch what the server
//! has, store it, tell its senders, and say what to show. No Flutter.
//!
//! The Dart wake (`initializeApp(background: true)`, `PushService`) does the
//! same and more. What this one cannot do, and any fault, goes to that one
//! ([`End::App`]): whatever was stored here it finds stored, and the rest as if
//! this had never run.

use std::collections::BTreeSet;
use std::path::Path;

use base64::{prelude::BASE64_STANDARD, Engine};
use prost::Message;
use serde_json::{json, Value};
use vartalap_store::proto::wire::PendingPage;
use vartalap_store::{Effect, Envelope, Error, Group, Roster, Store, Unread};

pub struct Answer {
    pub status: u16,
    pub body: Vec<u8>,
}

/// The phone, as a wake needs it.
pub trait Host {
    /// ms since 1970.
    fn now(&self) -> i64;
    /// Asks our server's API. None: no answer.
    fn get(&mut self, path: &str) -> Option<Answer>;
    /// The socket's frames over https (§5.11), as JSON.
    fn post_ops(&mut self, body: &str) -> Option<Answer>;
    /// Posts the notifications, without waiting for them. [unexplained]: we
    /// were woken and found nothing, so all it can say is "New activity".
    fn show(&mut self, unread: &Unread, unexplained: bool);
    /// A line for the tester log, worded as the app's: scripts/tick_times.py
    /// reads both.
    fn log(&mut self, line: &str);
    fn wait(&mut self, ms: i64);
}

#[derive(Debug, PartialEq)]
pub enum End {
    /// All of it is done. The photos and videos that came, by chat and
    /// message: they may go to the gallery.
    Done { media: Vec<(String, String)> },
    /// The app has to go on from here, and why.
    App(String),
}

/// How long to keep trying to send. Google gives a wake about 10 s, and the
/// app may need the rest of it.
const SEND_MS: i64 = 5000;

/// The next try is worth waiting for if it comes within this.
const SOON_MS: i64 = 3000;

/// [shown]: what the last notifications said was shown; [assets]: the app's
/// folder of files.
pub fn run(store: &mut Store, host: &mut impl Host, shown: &str, assets: &Path) -> End {
    store.alone = true;
    let mut wake = Wake {
        store,
        host,
        chats: BTreeSet::new(),
        people: BTreeSet::new(),
        media: vec![],
    };
    // its receipts first, whatever happened: the app will not see these
    // messages as new, so it would send none
    let pulled = wake.pull();
    let queued = wake.queue_receipts();
    let ended = pulled.and_then(|pulled| {
        queued?;
        // a name first, if one is missing: it would say "Unknown"
        if wake.people.is_empty() {
            wake.show(pulled, shown, assets)?;
            wake.send()
        } else {
            let sent = wake.send();
            wake.ask_names()?;
            wake.show(pulled, shown, assets)?;
            sent
        }
    });
    match ended {
        Ok(()) => End::Done { media: wake.media },
        Err(why) => End::App(why.0),
    }
}

/// Why the app has to go on.
struct Why(String);

impl From<Error> for Why {
    fn from(why: Error) -> Why {
        Why(why.to_string())
    }
}

type Result<T> = std::result::Result<T, Why>;

struct Wake<'a, H: Host> {
    store: &'a mut Store,
    host: &'a mut H,
    /// The chats of all that came, new or not: a wake that was killed may have
    /// stored a message and queued no receipt.
    chats: BTreeSet<String>,
    /// Those without a name.
    people: BTreeSet<String>,
    media: Vec<(String, String)>,
}

impl<H: Host> Wake<'_, H> {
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
        let effects = match self.store.receive(env, &Group::NotAsked, now) {
            Err(Error::UnknownGroup(id)) => {
                let group = self.group(&id)?;
                self.store.receive(env, &group, now)?
            }
            other => other?,
        };
        self.chats.insert(env.channel_id.clone());
        for effect in effects {
            match effect {
                Effect::New { channel } => {
                    self.chats.insert(channel);
                }
                Effect::Unnamed { user } => {
                    self.people.insert(user);
                }
                Effect::Media { channel, message } => self.media.push((channel, message)),
                // done already ([`Store::alone`]), or nothing to do for a
                // closed app: typing, a contact who joined, new keys (claimed
                // when their next message says so again)
                _ => {}
            }
        }
        Ok(())
    }

    /// A group we were added to, or one whose event never came.
    fn group(&mut self, id: &str) -> Result<Group> {
        let answer = self.get(&format!("/v3.0/channels/{id}"))?;
        match answer.status {
            200 => {
                let roster = serde_json::from_slice(&answer.body).ok();
                let roster = roster.as_ref().and_then(roster_of);
                let roster = roster.ok_or(Why("a group made no sense".into()))?;
                Ok(Group::Is(roster))
            }
            403 | 404 => Ok(Group::Gone),
            status => Err(Why(format!("a group answered {status}"))),
        }
    }

    fn get(&mut self, path: &str) -> Result<Answer> {
        self.host.get(path).ok_or(Why("no answer".into()))
    }

    fn queue_receipts(&mut self) -> Result<()> {
        let now = self.host.now();
        for channel in &self.chats {
            if !self.store.owes_receipt(channel)? {
                continue;
            }
            let (ops, marker) = self.store.queue_receipts(channel, false, now)?;
            for op in ops {
                self.host.log(&format!(
                    "ChatService: delivery receipt op={op} up to {marker}"
                ));
            }
        }
        Ok(())
    }

    /// Everything that is due, the receipts and what else waits. An error if
    /// something stays behind: the app sends it, or has Android try later.
    fn send(&mut self) -> Result<()> {
        let until = self.host.now() + SEND_MS;
        loop {
            while let Some(batch) = self.store.next_batch(self.host.now())? {
                // a long queue, or a server that says "later" at once
                if self.host.now() >= until {
                    self.store.unanswered(&batch, self.host.now())?;
                    return Err(Why("no time for all of it".into()));
                }
                for op in &batch.ops {
                    self.host.log(&format!("SyncScheduler: sent op={op}"));
                }
                let body = json!({ "frame": BASE64_STANDARD.encode(&batch.frame) });
                let answer = self.host.post_ops(&body.to_string());
                let now = self.host.now();
                let status = answer.as_ref().map(|answer| answer.status);
                let reply = answer.filter(|answer| answer.status == 200);
                let reply = reply.and_then(|answer| frame_of(&answer.body));
                if let Some(reply) = reply {
                    for (op, at) in self.store.answered(&batch, &reply, now)? {
                        self.host
                            .log(&format!("SyncScheduler: ack op={op} ok at {at}"));
                    }
                    continue;
                }
                self.store.unanswered(&batch, now)?;
                if let Some(status @ 400..=499) = status {
                    // signed out, or this build is refused: not for us to say
                    return Err(Why(format!("sending answered {status}")));
                }
            }
            let now = self.host.now();
            match self.store.unsent()? {
                None => return Ok(()),
                Some(at) if at > now && at <= now + SOON_MS && at < until => {
                    self.host.wait(at - now);
                }
                Some(_) => return Err(Why("something is still to be sent".into())),
            }
        }
    }

    fn ask_names(&mut self) -> Result<()> {
        for user in std::mem::take(&mut self.people) {
            // without a name it still shows, and the app asks again
            let answer = self.host.get(&format!("/v3.0/users/{user}"));
            let answer = answer.filter(|answer| answer.status == 200);
            let profile = answer.and_then(|answer| serde_json::from_slice(&answer.body).ok());
            let Some(profile): Option<Value> = profile else {
                continue;
            };
            let given = |name: &str| profile[name].as_str().map(String::from);
            let now = self.host.now();
            let (username, name) = (given("username"), given("displayName"));
            self.store
                .put_profile(&user, username, name, given("avatarUrl"), now)?;
        }
        Ok(())
    }

    fn show(&mut self, pulled: usize, shown: &str, assets: &Path) -> Result<()> {
        let unread = self.store.unread(shown, assets, self.host.now())?;
        let unexplained = pulled == 0 && unread.in_chats == 0;
        self.host.show(&unread, unexplained);
        Ok(())
    }
}

/// The Dart `groupRosterFromJson`.
fn roster_of(json: &Value) -> Option<Roster> {
    let text = |name: &str| json[name].as_str().map(String::from);
    let mut roles = std::collections::BTreeMap::new();
    for member in json["members"].as_array().into_iter().flatten() {
        roles.insert(member.as_str()?.to_string(), "member".to_string());
    }
    for (member, role) in json["roles"].as_object().into_iter().flatten() {
        roles.insert(member.clone(), role.as_str()?.to_string());
    }
    Some(Roster {
        name: text("name"),
        avatar_url: text("avatar_url"),
        roles: roles.into_iter().collect(),
        created_ms: json["created_at"].as_f64().unwrap_or(0.0) as i64,
    })
}

/// The `WsEnvelope` in an answer to `POST /wss/ops`.
fn frame_of(body: &[u8]) -> Option<Vec<u8>> {
    let json: Value = serde_json::from_slice(body).ok()?;
    BASE64_STANDARD.decode(json["frame"].as_str()?).ok()
}

/// For the platform to draw.
pub fn to_json(unread: &Unread) -> Value {
    let chats = unread.chats.iter().map(|chat| {
        let lines = chat
            .lines
            .iter()
            .map(|line| json!([line.text, line.at_ms, line.author, line.name, line.photo]));
        json!({
            "channel": chat.channel, "title": chat.title, "group": chat.group,
            "photo": chat.photo, "until": chat.until_ms, "lines": lines.collect::<Vec<_>>(),
        })
    });
    json!({
        "chats": chats.collect::<Vec<_>>(), "in_chats": unread.in_chats,
        "messages": unread.messages, "invites": unread.invites, "shown": unread.shown,
    })
}
