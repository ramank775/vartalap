//! Vartalap on the core (`courier`): what is in a message, where it is kept, and
//! what a notification says of it.

#[cfg(any(target_os = "android", target_os = "linux"))]
pub mod android;
mod channels;
pub mod dart;
mod files;
mod live;
#[macro_use]
mod messages;
mod act;
pub mod job;
mod notify;
mod online;
mod receive;
mod running;
mod sending;

pub use act::{run as act, Act, Acted};
pub use channels::{Group, Roster};
pub use notify::{Chat, Line, Unread};
pub use receive::{adopt_group, Effect};
pub use sending::queue_receipts;

use std::collections::{BTreeSet, HashMap};
use std::path::PathBuf;

use courier::rusqlite::{params, Connection};
use courier::wake::{Answer, Wakes, Why};
use courier::{App, Cx, Envelope, Error, Marks, Result};
use prost::Message;
use receive::Receiving;
use serde_json::{json, Value};

/// The payloads, from docs/proto.
#[allow(clippy::all)]
pub mod proto {
    include!(concat!(env!("OUT_DIR"), "/vartalap.v3.payload.rs"));
}

pub type Store = courier::Store<Vartalap>;

/// The one field of `ChatPayload` the encryption has a use for. Two encoded
/// messages in a row are one with the fields of both, and a phone that does not
/// know it skips it.
#[derive(Clone, PartialEq, prost::Message)]
struct QuantumFlag {
    #[prost(bool, tag = "80")]
    accepts_quantum: bool,
}

pub struct Vartalap {
    /// Settings › Privacy › Read receipts (decision 223): while off, a DM
    /// peer's read receipt counts as delivered only.
    pub read_receipts: bool,
    /// No app is running to do what an [`Effect`] asks, as for a push that
    /// finds it closed: see [`Error::NeedsApp`].
    pub alone: bool,
    /// A push says something came: to find nothing is worth a word.
    pub pushed: bool,
    /// §28: what we asked whom for, by channel and peer: the times between
    /// which a returned copy of our own message is kept.
    pub asked: HashMap<(String, String), (i64, i64)>,
    /// What the server said of groups we had no row for ([`Error::Ask`]).
    pub groups: HashMap<String, Group>,
    /// What the last notifications said was shown ([`Unread::shown`]).
    pub shown: String,
    /// The app's folder of files.
    pub assets: PathBuf,
    /// A wake's photos and videos, by chat and message: they may go to the
    /// gallery.
    pub media: Vec<(String, String)>,
    /// The chats of all that came in a wake.
    pub chats: BTreeSet<String>,
    /// Those in them without a name.
    pub people: BTreeSet<String>,
}

impl Default for Vartalap {
    fn default() -> Vartalap {
        Vartalap {
            read_receipts: true,
            alone: false,
            pushed: false,
            asked: HashMap::new(),
            groups: HashMap::new(),
            shown: "{}".into(),
            assets: PathBuf::new(),
            media: vec![],
            chats: BTreeSet::new(),
            people: BTreeSet::new(),
        }
    }
}

const GROUPS: &str = "/v3.0/channels/";
const PEOPLE: &str = "/v3.0/users/";

fn group_path(channel: &str) -> String {
    format!("{GROUPS}{channel}")
}

impl App for Vartalap {
    type Effect = Effect;

    /// `schemaVersion` in packages/vartalap_store/lib/src/schema.dart.
    const SCHEMA: i64 = 15;

    fn is_seen(&self, cx: &Cx<Effect>) -> Result<bool> {
        Receiving::is_seen(cx)
    }

    fn received(&mut self, cx: &mut Cx<Effect>, payload: &[u8], retry_of: &str) -> Result<()> {
        Receiving { cx, app: self }.payload(payload, retry_of)
    }

    fn unopened(&mut self, cx: &mut Cx<Effect>) -> Result<bool> {
        Receiving { cx, app: self }.placeholder()
    }

    fn ephemeral(&mut self, cx: &mut Cx<Effect>, payload: &[u8], by_server: bool) -> Result<()> {
        Receiving { cx, app: self }.ephemeral(payload, by_server)
    }

    fn server_event(&mut self, cx: &mut Cx<Effect>, event: &[u8]) -> Result<()> {
        Receiving { cx, app: self }.server_event(event)
    }

    fn knows_group(&mut self, cx: &mut Cx<Effect>) -> Result<bool> {
        let channel = cx.env.channel_id.clone();
        Receiving { cx, app: self }.fetch_group(&channel)
    }

    fn noticed(&mut self, cx: &mut Cx<Effect>, new_identity: bool, can_move: bool) -> Result<()> {
        let user = cx.env.sender_user.clone();
        if new_identity {
            cx.effects.push(Effect::NewIdentity { user: user.clone() });
        }
        if can_move {
            let device = cx.env.sender_device.clone();
            cx.effects.push(Effect::CanMove { user, device });
        }
        Ok(())
    }

    fn finish(&mut self, cx: &mut Cx<Effect>) -> Result<()> {
        for effect in &cx.effects {
            if let Effect::NewIdentity { user } = effect {
                // after the op, which may have made the chat to say so in
                channels::note_new_identity(cx.db, user, cx.now)?;
            }
            if self.alone && !live::without_app(cx.db, cx.me, &cx.env, effect, cx.now)? {
                return Err(Error::NeedsApp);
            }
        }
        Ok(())
    }

    fn members(&self, db: &Connection, group: &str) -> Result<Vec<String>> {
        channels::members(db, group)
    }

    fn peer(&self, db: &Connection, me: &str, channel: &str) -> Result<Option<String>> {
        channels::dm_peer(db, me, channel)
    }

    fn marks(&self, kind: &str, payload: &[u8]) -> Marks {
        sending::marks(kind, payload)
    }

    fn leaving(&self, db: &Connection, message: &str, now: i64) -> Result<()> {
        db.prepare_cached(
            "UPDATE messages SET message_state = 'sending', state_updated_at = ?
              WHERE message_id = ? AND message_state = 'pending'",
        )?
        .execute(params![now, message])?;
        Ok(())
    }

    fn sent(&self, db: &Connection, kind: &str, message: &str, at: i64, now: i64) -> Result<()> {
        sending::sent(db, kind, message, at, now)
    }

    fn failed(
        &self,
        db: &Connection,
        op_id: &str,
        kind: &str,
        message: &str,
        now: i64,
    ) -> Result<()> {
        sending::undo(db, op_id, kind, message, now)
    }

    fn kept(&self, db: &Connection, message: &str, now: i64) -> Result<()> {
        db.prepare_cached(
            "UPDATE messages SET message_state = 'read', state_updated_at = ?
              WHERE message_id = ? AND message_state IN ('pending', 'sending', 'sent', 'delivered')",
        )?
        .execute(params![now, message])?;
        Ok(())
    }

    fn new_identity(&self, db: &Connection, user: &str, now: i64) -> Result<()> {
        channels::note_new_identity(db, user, now)
    }

    fn flag_quantum(&self, payload: &mut Vec<u8>) {
        let flag = QuantumFlag {
            accepts_quantum: true,
        };
        flag.encode(payload).expect("a Vec grows");
    }

    fn takes_quantum(&self, payload: &[u8]) -> bool {
        QuantumFlag::decode(payload).is_ok_and(|flag| flag.accepts_quantum)
    }
}

/// What a phone is told to show.
pub enum Shown {
    /// After a wake. [unexplained]: a push came and we found nothing, so all it
    /// can say is "New activity".
    Woken { unread: Unread, unexplained: bool },
    /// After a notification's button.
    Acted(Acted),
}

impl Shown {
    /// For the platform to draw.
    pub fn to_json(&self) -> Value {
        match self {
            Shown::Woken {
                unread,
                unexplained,
            } => json!({ "unread": notify::to_json(unread), "unexplained": unexplained }),
            Shown::Acted(acted) => json!({ "acted": act::to_json(acted) }),
        }
    }
}

impl Wakes for Vartalap {
    type Shown = Shown;

    fn begin(&mut self) {
        self.alone = true;
    }

    fn came(&mut self, env: &Envelope, effects: Vec<Effect>) {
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
                // done already ([`Vartalap::alone`]), or nothing to do for a
                // closed app: typing, a contact who joined, new keys (claimed
                // when their next message says so again)
                _ => {}
            }
        }
    }

    fn tell(&mut self, db: &mut Connection, me: &str, now: i64) -> Result<Vec<String>> {
        let mut lines = vec![];
        for channel in &self.chats {
            if sending::owes_receipt(db, me, channel)? {
                let (ops, marker) =
                    queue_receipts(db, me, self.read_receipts, channel, false, now)?;
                let line = |op| format!("ChatService: delivery receipt op={op} up to {marker}");
                lines.extend(ops.iter().map(line));
            }
        }
        Ok(lines)
    }

    fn wants(&mut self) -> Vec<String> {
        // a name first, if one is missing: it would say "Unknown"
        let people = std::mem::take(&mut self.people);
        people
            .iter()
            .map(|user| format!("{PEOPLE}{user}"))
            .collect()
    }

    fn answer(
        &mut self,
        db: &mut Connection,
        _me: &str,
        path: &str,
        answer: &Answer,
        now: i64,
    ) -> courier::wake::Result<()> {
        let json: Option<Value> = serde_json::from_slice(&answer.body).ok();
        if let Some(group) = path.strip_prefix(GROUPS) {
            let said = match answer.status {
                200 => Group::Is(
                    json.as_ref()
                        .and_then(Roster::from_json)
                        .ok_or(Why("a group made no sense".into()))?,
                ),
                403 | 404 => Group::Gone,
                status => return Err(Why(format!("a group answered {status}"))),
            };
            self.groups.insert(group.into(), said);
        } else if let (Some(user), 200, Some(json)) =
            (path.strip_prefix(PEOPLE), answer.status, json)
        {
            // without a name it still shows, and the app asks again
            let given = |name: &str| json[name].as_str().map(String::from);
            let (username, name) = (given("username"), given("displayName"));
            receive::put_profile(db, user, username, name, given("avatarUrl"), now)?;
        }
        Ok(())
    }

    fn show(&mut self, db: &mut Connection, me: &str, pulled: usize, now: i64) -> Result<Shown> {
        let unread = notify::unread(db, me, &self.shown, &self.assets, now)?;
        Ok(Shown::Woken {
            unexplained: self.pushed && pulled == 0 && unread.in_chats == 0,
            unread,
        })
    }
}

#[test]
fn a_message_can_say_its_phone_takes_the_new_encryption() {
    use proto::{ChatPayload, ChatPayloadType};
    let chat = ChatPayload {
        r#type: ChatPayloadType::TypeMessageCreate.into(),
        body: "hello".into(),
        ..Default::default()
    };
    let app = Vartalap::default();
    let plain = chat.encode_to_vec();
    assert!(!app.takes_quantum(&plain));
    let mut flagged = plain.clone();
    app.flag_quantum(&mut flagged);
    assert!(app.takes_quantum(&flagged));
    // the Dart code is tested with these bytes (test/services/rust_crypto_test.dart)
    assert_eq!(flagged, [&plain[..], &[0x80, 5, 1]].concat());
    assert_eq!(ChatPayload::decode(&flagged[..]).unwrap().body, "hello");
}
