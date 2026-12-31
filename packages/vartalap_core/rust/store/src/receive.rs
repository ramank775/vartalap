//! One op from the server, start to finish: the Dart `InboundReceiver`.

use std::collections::HashMap;

use prost::Message as _;
use rusqlite::{params, Connection, TransactionBehavior};
use uuid::Uuid;

use crate::channels::{self, Group};
use crate::envelope::{dm_channel, is_dm, made_ms, user_of, Envelope, SERVER_EVENT};
use crate::messages::{self, Message, State, Targeted, UNDECRYPTED};
use crate::proto::payload::{
    server_event_payload::Body, ChatPayload, ChatPayloadType as Type, EventRsvp, InviteAnswer,
    MessageStateValue, ServerEventPayload,
};
use crate::{live, sealed, Error, Result, Store};

/// What an op leaves for the app to do, once it is stored.
#[derive(Clone, Debug, PartialEq)]
pub enum Effect {
    /// Something from someone else is new in this chat: a message to tell its
    /// author we have, or an invite. Both notify.
    New { channel: String },
    /// With [`Store::alone`]: a photo or video came that may go to the gallery
    /// (Settings › Chats › Media visibility).
    Media { channel: String, message: String },
    /// No name for this person yet: ask the server for their profile.
    Unnamed { user: String },
    Typing {
        channel: String,
        user: String,
        on: bool,
        at_ms: i64,
    },
    /// A live location's position, stop or permission: its `ChatPayload`.
    LiveLocation { payload: Vec<u8> },
    /// This person's phone has new keys. Their chats say so already.
    NewIdentity { user: String },
    /// This phone of theirs takes the new encryption (§6a.9): claim its keys,
    /// and the next message moves over.
    CanMove { user: String, device: String },
    /// Someone in the address book has an account now: look it up again.
    ContactJoined { user: String },
    /// §28: this phone lost messages of its own in [channel]: ask [peer] for
    /// its copies of those after [since_ms] up to [up_to_ms].
    AskOwn {
        channel: String,
        peer: String,
        since_ms: i64,
        up_to_ms: i64,
    },
    /// §28: [peer] lost theirs: send ours back.
    SendBack {
        channel: String,
        peer: String,
        since_ms: i64,
        up_to_ms: i64,
    },
}

/// What was in an op's sealed payload.
#[derive(Clone, Debug, PartialEq)]
pub enum Opening {
    /// A `ChatPayload`, and the op it re-sends ("" for none).
    Read { payload: Vec<u8>, retry_of: String },
    /// Something for the encryption itself, dealt with.
    Taken,
    /// It will never open here.
    Never,
}

/// The parts of a `ChatPayload` that are stored as they came, or by whether
/// they came at all: on the wire a message, a text and bytes are one thing.
#[derive(Clone, PartialEq, prost::Message)]
struct Raw {
    #[prost(bytes = "vec", optional, tag = "10")]
    body: Option<Vec<u8>>,
    #[prost(bytes = "vec", optional, tag = "11")]
    content_type: Option<Vec<u8>>,
    #[prost(bytes = "vec", repeated, tag = "12")]
    attachments: Vec<Vec<u8>>,
    #[prost(bytes = "vec", optional, tag = "21")]
    reply_to: Option<Vec<u8>>,
    #[prost(bytes = "vec", optional, tag = "40")]
    forward_source: Option<Vec<u8>>,
    #[prost(bytes = "vec", optional, tag = "71")]
    secure_box: Option<Vec<u8>>,
    #[prost(bytes = "vec", optional, tag = "72")]
    secure_key: Option<Vec<u8>>,
    #[prost(bytes = "vec", optional, tag = "75")]
    link_preview: Option<Vec<u8>>,
}

/// A `ChatPayload`, every part of it checked.
struct Chat {
    p: ChatPayload,
    raw: Raw,
    /// "" for none.
    message: String,
    reply_to: Option<String>,
}

fn id_text(bytes: &[u8]) -> Option<String> {
    Uuid::from_slice(bytes).ok().map(|id| id.to_string())
}

impl Chat {
    fn read(payload: &[u8]) -> Option<Chat> {
        let p = ChatPayload::decode(payload).ok()?;
        let raw = Raw::decode(payload).ok()?;
        let message = match &p.message_id[..] {
            [] => String::new(),
            id => id_text(id)?,
        };
        let reply_to = match &raw.reply_to {
            Some(id) => Some(id_text(id)?),
            None => None,
        };
        Some(Chat {
            p,
            raw,
            message,
            reply_to,
        })
    }

    fn body(&self) -> Option<&str> {
        self.raw.body.as_ref().map(|_| &self.p.body[..])
    }

    fn content_type(&self) -> Option<&str> {
        let given = self.raw.content_type.as_ref();
        given.map(|_| &self.p.content_type[..])
    }

    /// Kept as a `ChatPayload` of only these, which is how they are read back.
    fn attachments(&self) -> Option<Vec<u8>> {
        let kept = Raw {
            attachments: self.raw.attachments.clone(),
            ..Default::default()
        };
        (!kept.attachments.is_empty()).then(|| kept.encode_to_vec())
    }

    /// Has a photo or video, and is not meant to go again (decision 222).
    fn may_be_kept(&self) -> bool {
        let is_media = |mime: &str| mime.starts_with("image/") || mime.starts_with("video/");
        self.p.timer_sec == 0
            && self.p.secure_box.is_empty()
            && self.p.attachments.iter().any(|a| is_media(&a.mime_type))
    }

    /// The same for a secure message's box and key (decision 222).
    fn secure(&self) -> Option<Vec<u8>> {
        let kept = Raw {
            secure_box: self.raw.secure_box.clone(),
            secure_key: self.raw.secure_key.clone(),
            ..Default::default()
        };
        (!self.p.secure_box.is_empty()).then(|| kept.encode_to_vec())
    }

    /// §27: dropped whole when over the limits; the text still shows.
    fn link_preview(&self) -> Option<Vec<u8>> {
        let p = self.p.link_preview.as_ref()?;
        let long = |text: &str, most| text.encode_utf16().count() > most;
        let over = p.image_jpeg.len() > 64 * 1024
            || long(&p.url, 2048)
            || long(&p.title, 1024)
            || long(&p.description, 2048)
            || long(&p.site_name, 256);
        self.raw.link_preview.clone().filter(|_| !over)
    }

    /// A secure message's title (§20.4): on one line, at most 60 characters.
    fn secure_title(&self) -> String {
        let blank = |c: char| c.is_whitespace() || c == '\u{feff}';
        let words = self.p.secure_title.split(blank).filter(|w| !w.is_empty());
        let line = words.collect::<Vec<_>>().join(" ");
        line.chars()
            .take(60)
            .collect::<String>()
            .trim_end()
            .to_string()
    }
}

impl Store {
    /// [`Store::receive`] with another way to open what is sealed. [group]:
    /// what the server says of the op's group, once it was asked.
    pub fn receive_with(
        &mut self,
        env: &Envelope,
        group: &Group,
        now: i64,
        open: impl FnOnce(&Connection, &Envelope, &mut Vec<Effect>) -> Result<Opening>,
    ) -> Result<Vec<Effect>> {
        // Immediate: another engine of the app may be receiving the same op
        let tx = self
            .db
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let mut op = Op {
            db: &tx,
            env: env.clone(),
            group,
            now,
            me: &self.me.user,
            read_receipts: self.read_receipts,
            alone: self.alone,
            asked: &mut self.asked,
            effects: vec![],
        };
        op.apply(open)?;
        if op.is_seen()? {
            sealed::applied(&tx, &self.me, env)?;
        }
        let effects = op.effects;
        for effect in &effects {
            if let Effect::NewIdentity { user } = effect {
                channels::note_new_identity(&tx, user, now)?;
            }
            if self.alone && !live::without_app(&tx, &self.me.user, env, effect, now)? {
                return Err(Error::NeedsApp);
            }
        }
        tx.commit()?;
        Ok(effects)
    }

    /// §10.6: the newest server time among the ops handled, where the next
    /// pull starts.
    pub fn pointer(&self) -> Result<i64> {
        let pointer = "SELECT COALESCE(MAX(newest_handled_ms), 0) FROM sync_state";
        Ok(self.db.query_row(pointer, [], |row| row.get(0))?)
    }

    /// Never back.
    pub fn move_pointer(&self, ms: i64) -> Result<()> {
        self.db
            .prepare_cached(
                "INSERT INTO sync_state (id, newest_handled_ms) VALUES (1, ?)
                 ON CONFLICT (id) DO UPDATE SET
                   newest_handled_ms = MAX(newest_handled_ms, excluded.newest_handled_ms)",
            )?
            .execute([ms])?;
        Ok(())
    }

    /// A group the server lists us in (§15.6): one this phone has no row for,
    /// or left. Whom in it to ask the server about.
    pub fn adopt_group(
        &mut self,
        channel: &str,
        roster: &channels::Roster,
        now: i64,
    ) -> Result<Vec<Effect>> {
        let tx = self
            .db
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let mut effects = vec![];
        if channels::adopt(&tx, &self.me.user, channel, roster, now)? {
            let users = roster.roles.iter().map(|(user, _)| &user[..]);
            unnamed(&tx, &self.me.user, users, &mut effects)?;
        }
        tx.commit()?;
        Ok(effects)
    }

    /// A person as the server describes them, for [`Effect::Unnamed`].
    pub fn put_profile(
        &self,
        user: &str,
        username: Option<String>,
        name: Option<String>,
        avatar_url: Option<String>,
        now: i64,
    ) -> Result<()> {
        let given = |text: Option<String>| Some(text.unwrap_or_default());
        let mut values = vec![
            ("display_name", given(name)),
            ("avatar_url", given(avatar_url)),
        ];
        if username.as_ref().is_some_and(|name| !name.is_empty()) {
            values.push(("username", username));
        }
        let values: Vec<_> = values.iter().map(|(column, v)| (*column, v)).collect();
        channels::put_contact(&self.db, user, &values, now)
    }
}

/// Which of [users] have no name here (decision 79).
fn unnamed<'a>(
    db: &Connection,
    me: &str,
    users: impl IntoIterator<Item = &'a str>,
    effects: &mut Vec<Effect>,
) -> Result<()> {
    for user in users {
        if user != me && !channels::is_known(db, user)? {
            effects.push(Effect::Unnamed { user: user.into() });
        }
    }
    Ok(())
}

/// The op being received, in its transaction.
struct Op<'a> {
    db: &'a Connection,
    env: Envelope,
    group: &'a Group,
    now: i64,
    me: &'a str,
    read_receipts: bool,
    alone: bool,
    asked: &'a mut HashMap<(String, String), (i64, i64)>,
    effects: Vec<Effect>,
}

impl Op<'_> {
    fn apply(
        &mut self,
        open: impl FnOnce(&Connection, &Envelope, &mut Vec<Effect>) -> Result<Opening>,
    ) -> Result<()> {
        let env = self.env.clone();
        if env.channel_id.is_empty() || env.op_id.is_empty() || env.payload.is_empty() {
            return Ok(());
        }
        if env.ephemeral {
            return self.ephemeral(open);
        }
        if self.is_seen()? {
            return Ok(());
        }
        if env.payload[0] == SERVER_EVENT {
            // one that does not parse is dropped
            return match ServerEventPayload::decode(&env.payload[1..]) {
                Ok(event) => self.server_event(event),
                Err(_) => Ok(()),
            };
        }
        // A DM is never created nor announced: its first op introduces it. Its
        // id must be ours and the sender's, as the server checks too.
        let dm = is_dm(&env.channel_id);
        if dm {
            let sender = &env.sender_user;
            if sender.is_empty() || dm_channel(self.me, sender) != env.channel_id {
                return Ok(());
            }
        } else if !self.fetch_group(&env.channel_id)? {
            // not ours to see, so there is nowhere to store it
            return Ok(());
        }
        // Opened before the chat is made: a group key never makes one.
        let (payload, retry_of) = match open(self.db, &env, &mut self.effects)? {
            Opening::Read { payload, retry_of } => (payload, retry_of),
            Opening::Taken => return Ok(()),
            Opening::Never if is_lossy(&env) => return Ok(()),
            Opening::Never => {
                if dm {
                    self.ensure_dm()?;
                }
                return self.placeholder();
            }
        };
        let Some(chat) = Chat::read(&payload) else {
            return Ok(());
        };
        // the re-send of one this phone could not open takes its place in the
        // chat too; a group's receipt had one as well, in the DM it came over
        if !retry_of.is_empty() {
            let placeholder = format!("undecrypted:{}:{retry_of}", env.sender_user);
            if let Some(at) = messages::remove_placeholder(self.db, &placeholder)? {
                self.env.server_ms = at;
            }
        }
        if dm {
            if !chat.p.group_id.is_empty() {
                // a group's receipt comes to its authors over 1:1 (decision
                // 218); it makes no chat here
                return self.group_receipt(&chat);
            }
            self.ensure_dm()?;
        }
        self.chat(&chat, &payload, &retry_of, dm)
    }

    fn chat(&mut self, chat: &Chat, payload: &[u8], retry_of: &str, dm: bool) -> Result<()> {
        let channel = self.env.channel_id.clone();
        let targeted = |kind: &str| Targeted {
            op_id: self.env.op_id.clone(),
            channel: channel.clone(),
            message: chat.message.clone(),
            kind: kind.into(),
            sender: self.env.sender_user.clone(),
            server_ms: self.env.server_ms,
            ..Default::default()
        };
        let op = match chat.p.r#type() {
            Type::TypeMessageCreate | Type::TypeMessageForward => {
                let from = self.env.sender_user.clone();
                self.store_chat(chat, &from, self.env.client_ms(), self.env.server_ms)?;
                if from != self.me {
                    if self.alone && chat.may_be_kept() {
                        let channel = channel.clone();
                        let message = chat.message.clone();
                        self.effects.push(Effect::Media { channel, message });
                    }
                    self.effects.push(Effect::New { channel });
                }
                None
            }
            Type::TypeMessageUpdate => Some(Targeted {
                body: chat.body().map(Into::into),
                content_type: chat.content_type().map(Into::into),
                attachments: chat.attachments(),
                ..targeted("update")
            }),
            Type::TypeMessageDelete => Some(Targeted {
                made_ms: made_ms(retry_of),
                ..targeted("delete")
            }),
            Type::TypeReactionAdd => Some(Targeted {
                emoji: Some(chat.p.emoji.clone()),
                ..targeted("reaction_add")
            }),
            Type::TypeReactionRemove => Some(Targeted {
                emoji: Some(chat.p.emoji.clone()),
                ..targeted("reaction_remove")
            }),
            Type::TypeEventRsvp => match chat.p.event_rsvp() {
                EventRsvp::Unspecified => None,
                answer => Some(Targeted {
                    emoji: Some(
                        if answer == EventRsvp::Going {
                            "going"
                        } else {
                            "not_going"
                        }
                        .into(),
                    ),
                    ..targeted("rsvp")
                }),
            },
            Type::TypeReadReceipt => {
                // off, a DM's peer only got it (WhatsApp: who sends none sees
                // none); a group's are applied as ever
                let state = if dm && !self.read_receipts {
                    State::Delivered
                } else {
                    State::Read
                };
                self.receipt(chat, state, &channel)?;
                None
            }
            Type::TypeDeliveryReceipt => {
                self.receipt(chat, State::Delivered, &channel)?;
                None
            }
            Type::TypeMessageResendRequest | Type::TypeMessageResent => {
                self.own_messages(chat, &channel)?;
                None
            }
            Type::TypeLiveLocationUpdate
            | Type::TypeLiveLocationStop
            | Type::TypeLiveLocationControl
            | Type::TypeLiveLocationPermission => {
                self.effects.push(Effect::LiveLocation {
                    payload: payload.into(),
                });
                None
            }
            // only ever ephemeral: stale by now
            Type::TypeTyping => None,
            // from a later version: not marked seen, so that an app that knows
            // it can apply it when it comes again
            Type::TypeUnspecified => return Ok(()),
        };
        if let Some(op) = op {
            messages::apply_or_park(self.db, &op, self.now)?;
        }
        self.mark_seen()
    }

    /// A group's receipt may be remembered in the group ([`Op::group_receipt`]):
    /// with no chat for this op, those are looked through too.
    fn is_seen(&self) -> Result<bool> {
        Ok(self
            .db
            .prepare_cached(
                "SELECT 1 FROM op_id_seen WHERE op_id = ?2 AND channel_id IN (
                   SELECT ?1 UNION ALL
                   SELECT channel_id FROM channels WHERE kind = 'group'
                      AND NOT EXISTS (SELECT 1 FROM channels WHERE channel_id = ?1))",
            )?
            .exists([&self.env.channel_id, &self.env.op_id])?)
    }

    /// An op is applied once (§7.2).
    fn mark_seen(&self) -> Result<()> {
        self.mark_seen_in(&self.env.channel_id)
    }

    fn mark_seen_in(&self, channel: &str) -> Result<()> {
        self.db
            .prepare_cached(
                "INSERT OR IGNORE INTO op_id_seen (channel_id, op_id, seen_at)
                 SELECT ?1, ?2, ?3
                  WHERE EXISTS (SELECT 1 FROM channels WHERE channel_id = ?1)",
            )?
            .execute(params![channel, self.env.op_id, self.now])?;
        Ok(())
    }

    fn at(&self) -> i64 {
        match self.env.server_ms {
            0 => self.now,
            at => at,
        }
    }

    fn unnamed<'u>(&mut self, users: impl IntoIterator<Item = &'u str>) -> Result<()> {
        unnamed(self.db, self.me, users, &mut self.effects)
    }

    /// Whether we hold [channel], making it from the server's answer if not.
    fn fetch_group(&mut self, channel: &str) -> Result<bool> {
        if channels::exists(self.db, channel)? {
            return Ok(true);
        }
        match self.group {
            Group::NotAsked => Err(Error::UnknownGroup(channel.into())),
            Group::Gone => Ok(false),
            Group::Is(roster) => {
                channels::adopt(self.db, self.me, channel, roster, self.now)?;
                self.unnamed(roster.roles.iter().map(|(user, _)| &user[..]))?;
                Ok(true)
            }
        }
    }

    /// The DM the sender spoke on first. It has no name: the chat list shows
    /// the person's.
    fn ensure_dm(&mut self) -> Result<()> {
        let Envelope {
            channel_id,
            sender_user,
            ..
        } = self.env.clone();
        if channels::exists(self.db, &channel_id)? {
            return Ok(());
        }
        let at = self.at();
        channels::insert(self.db, &channel_id, "one_to_one", self.me, at, None, None)?;
        channels::add_member(self.db, &channel_id, self.me, "owner", at)?;
        channels::add_member(self.db, &channel_id, &sender_user, "member", at)?;
        self.unnamed([&sender_user[..]])
    }

    fn store_chat(&self, chat: &Chat, author: &str, client_ms: i64, server_ms: i64) -> Result<()> {
        // a secure message's body is its title and nothing else (§20.4)
        let title = chat.secure_title();
        let secure = chat.secure();
        let body = if secure.is_some() {
            channels::some(&title)
        } else {
            chat.body()
        };
        // a forward shows as one even without its source (§25), a create
        // never, a returned copy as it was
        let source = chat.raw.forward_source.clone();
        let forward_source = match chat.p.r#type() {
            Type::TypeMessageForward => Some(source.unwrap_or_default()),
            Type::TypeMessageResent => source,
            _ => None,
        };
        let message = Message {
            id: &chat.message,
            channel: &self.env.channel_id,
            author,
            body,
            content_type: chat.content_type(),
            reply_to: chat.reply_to.as_deref(),
            attachments: chat.attachments(),
            forward_source,
            client_ms,
            server_ms,
            timer_sec: Some(chat.p.timer_sec).filter(|sec| *sec > 0),
            secure,
            link_preview: chat.link_preview(),
        };
        messages::insert(self.db, self.me, &message, self.now)
    }

    /// "Waiting for this message", where it would be, and its sender asked for it
    /// again (decision 188).
    fn placeholder(&mut self) -> Result<()> {
        let env = &self.env;
        let message = Message {
            id: &format!("undecrypted:{}:{}", env.sender_user, env.op_id),
            channel: &env.channel_id,
            author: &env.sender_user,
            content_type: Some(UNDECRYPTED),
            client_ms: env.client_ms(),
            server_ms: env.server_ms,
            ..Default::default()
        };
        messages::insert(self.db, self.me, &message, self.now)?;
        self.mark_seen()?;
        sealed::ask_again(self.db, self.me, &self.env, self.now)
    }

    /// Typing: told, never stored. One that does not open is dropped.
    fn ephemeral(
        &mut self,
        open: impl FnOnce(&Connection, &Envelope, &mut Vec<Effect>) -> Result<Opening>,
    ) -> Result<()> {
        let env = &self.env;
        let on = if env.payload[0] == SERVER_EVENT {
            match ServerEventPayload::decode(&env.payload[1..]).map(|event| event.body) {
                Ok(Some(Body::Typing(typing))) => typing.is_typing,
                _ => return Ok(()),
            }
        } else {
            let Opening::Read { payload, .. } = open(self.db, env, &mut self.effects)? else {
                return Ok(());
            };
            match ChatPayload::decode(&payload[..]) {
                Ok(chat) if chat.r#type() == Type::TypeTyping => chat.is_typing,
                _ => return Ok(()),
            }
        };
        self.effects.push(Effect::Typing {
            channel: env.channel_id.clone(),
            user: env.sender_user.clone(),
            on,
            at_ms: env.client_ms(),
        });
        Ok(())
    }

    /// Decision 218: a member's receipt for a group, or §28's two, come over
    /// 1:1 and name the group; applied to it as if they had come there.
    fn group_receipt(&mut self, chat: &Chat) -> Result<()> {
        let Some(group) = id_text(&chat.p.group_id) else {
            return Ok(());
        };
        match chat.p.r#type() {
            Type::TypeReadReceipt => self.receipt(chat, State::Read, &group)?,
            Type::TypeDeliveryReceipt => self.receipt(chat, State::Delivered, &group)?,
            Type::TypeMessageResendRequest | Type::TypeMessageResent => {
                if !channels::exists(self.db, &group)? {
                    return Ok(());
                }
                self.own_messages(chat, &group)?;
            }
            _ => return Ok(()),
        }
        // with no chat with its sender it is remembered in the group: given
        // again it would not open, and look like a message to wait for
        if channels::exists(self.db, &self.env.channel_id)? {
            self.mark_seen()
        } else {
            self.mark_seen_in(&group)
        }
    }

    fn receipt(&mut self, chat: &Chat, state: State, channel: &str) -> Result<()> {
        let marker = chat.p.marker_server_timestamp_ms as i64;
        let from = self.env.sender_user.clone();
        if from == self.me || marker <= 0 {
            return Ok(());
        }
        let at = self.env.server_ms;
        messages::receipt(self.db, self.me, channel, &from, state, marker, at)?;
        let Some(since_ms) = messages::lost_since(self.db, self.me, channel, marker)? else {
            return Ok(());
        };
        let key = (channel.to_string(), from.clone());
        let before = self.asked.get(&key);
        if before.is_none_or(|(_, up_to)| *up_to != marker) {
            self.asked.insert(key, (since_ms, marker));
            self.effects.push(Effect::AskOwn {
                channel: channel.into(),
                peer: from,
                since_ms,
                up_to_ms: marker,
            });
        }
        Ok(())
    }

    /// §28: the sender asks for its own messages back, or answers our asking
    /// with one of ours: kept only if we asked it for that time and its id
    /// carries our user id.
    fn own_messages(&mut self, chat: &Chat, channel: &str) -> Result<()> {
        let at = chat.p.marker_server_timestamp_ms as i64;
        let from = self.env.sender_user.clone();
        if from == self.me || at <= 0 {
            return Ok(());
        }
        if chat.p.r#type() == Type::TypeMessageResendRequest {
            self.effects.push(Effect::SendBack {
                channel: channel.into(),
                peer: from,
                since_ms: chat.p.since_server_timestamp_ms as i64,
                up_to_ms: at,
            });
            return Ok(());
        }
        let asked = self.asked.get(&(channel.to_string(), from));
        let wanted = asked.is_some_and(|(since, up_to)| at > *since && at <= *up_to);
        let ours = Uuid::from_slice(&chat.p.message_id).is_ok_and(|id| user_of(&id) == self.me);
        if wanted && ours {
            let own_channel = std::mem::replace(&mut self.env.channel_id, channel.into());
            let made = made_ms(&chat.message).unwrap_or(at);
            self.store_chat(chat, self.me, made, at)?;
            self.mark_seen_in(channel)?;
            self.env.channel_id = own_channel;
            // the sender had it, so it got there
            let state = State::Delivered;
            messages::set_state(self.db, &chat.message, state, self.env.server_ms)?;
        }
        Ok(())
    }

    fn server_event(&mut self, event: ServerEventPayload) -> Result<()> {
        let db = self.db;
        let env = self.env.clone();
        match event.body {
            Some(Body::ChannelCreated(e)) => {
                if !channels::exists(db, &e.channel_id)? {
                    let at = e.created_at_ms as i64;
                    let name = channels::some(&e.name);
                    channels::insert(db, &e.channel_id, &e.kind, &e.creator, at, name, None)?;
                    for user in &e.members {
                        let role = if *user == e.creator {
                            "owner"
                        } else {
                            "member"
                        };
                        channels::add_member(db, &e.channel_id, user, role, at)?;
                    }
                    self.note(("created", &[], Some(&e.name)), "")?;
                    self.note(("added", &[self.me.to_string()], None), "-1")?;
                }
                self.unnamed(e.members.iter().map(|user| &user[..]))?;
            }
            Some(Body::MemberAdded(e)) => {
                // an accepted invite (decision 221)
                for user in &e.members {
                    channels::remove_invites(db, &e.channel_id, Some(user))?;
                }
                let added = |users: &[String]| users.iter().any(|user| user == self.me);
                if channels::exists(db, &e.channel_id)? {
                    let before = channels::members(db, &e.channel_id)?;
                    for user in &e.members {
                        let at = e.added_at_ms as i64;
                        channels::put_member(db, &e.channel_id, user, &e.role, at)?;
                    }
                    // the same event says a new role (decision 80): that is no
                    // line in the chat
                    let mut new = e.members.clone();
                    new.retain(|user| !before.contains(user));
                    if added(&new) {
                        channels::set_gone(db, &e.channel_id, false)?;
                    }
                    if !new.is_empty() {
                        self.note(("added", &new, None), "")?;
                    }
                } else if added(&e.members) && self.fetch_group(&e.channel_id)? {
                    self.note(("added", &e.members, None), "")?;
                }
                self.unnamed(e.members.iter().map(|user| &user[..]))?;
            }
            Some(Body::MemberRemoved(e)) => {
                // a chat we were removed from stays, read only
                if channels::exists(db, &e.channel_id)? {
                    channels::remove_member(db, &e.channel_id, &e.member, e.removed_at_ms as i64)?;
                    let kind = if env.sender_user == e.member {
                        "left"
                    } else {
                        "removed"
                    };
                    self.note((kind, &[e.member], None), "")?;
                }
            }
            Some(Body::ChannelEdited(e)) if !e.channel_id.is_empty() => {
                if channels::exists(db, &e.channel_id)? {
                    if let Some(name) = &e.name {
                        self.note(("renamed", &[], Some(name)), "")?;
                    }
                    if let Some(url) = &e.avatar_url {
                        self.note(("photo", &[], Some(url)), "-photo")?;
                    }
                }
                let values = [("name", &e.name), ("avatar_url", &e.avatar_url)];
                channels::set(db, "channels", "channel_id", &e.channel_id, &values)?;
            }
            Some(Body::ChannelDeleted(e)) if !e.channel_id.is_empty() => {
                channels::set_gone(db, &e.channel_id, true)?;
                // its invitees hear of it too (decision 221)
                channels::remove_invites(db, &e.channel_id, None)?;
            }
            Some(Body::ProfileEdited(e)) if !e.user_id.is_empty() => {
                let values = [
                    ("display_name", &e.display_name),
                    ("avatar_url", &e.avatar_url),
                    ("status_text", &e.status_text),
                ];
                channels::put_contact(db, &e.user_id, &values, self.now)?;
            }
            Some(Body::UsernameChanged(e)) if !e.user_id.is_empty() => {
                let values = [("username", &Some(e.new_username))];
                channels::put_contact(db, &e.user_id, &values, self.now)?;
            }
            Some(Body::MessageStateChanged(e)) => {
                let state = match e.new_state() {
                    MessageStateValue::MessageStateDelivered => Some(State::Delivered),
                    MessageStateValue::MessageStateRead => Some(State::Read),
                    MessageStateValue::MessageStateRejected => Some(State::Rejected),
                    MessageStateValue::MessageStateUnspecified => None,
                };
                if let Some(state) = state {
                    messages::set_state(db, &e.message_id, state, e.changed_at_ms as i64)?;
                }
            }
            Some(Body::InviteSent(e)) => {
                let at = e.at_ms as i64;
                let from = &env.sender_user;
                if e.channel_id.is_empty() || e.users.iter().any(|user| user == self.me) {
                    // to us; a 1:1 invite comes on the pair's own chat
                    let group = channels::some(&e.channel_id);
                    let channel = group.unwrap_or(&env.channel_id);
                    let name = channels::some(&e.name);
                    channels::put_invite(db, channel, self.me, from, name, at)?;
                    self.unnamed([&from[..]])?;
                    self.effects.push(Effect::New {
                        channel: channel.into(),
                    });
                } else if channels::exists(db, &e.channel_id)? {
                    for user in &e.users {
                        channels::put_invite(db, &e.channel_id, user, from, None, at)?;
                    }
                    self.note(("invited", &e.users, None), "")?;
                    self.unnamed(e.users.iter().map(|user| &user[..]))?;
                }
            }
            Some(Body::InviteAnswered(e)) => {
                if !e.channel_id.is_empty() {
                    channels::remove_invites(db, &e.channel_id, Some(&e.user))?;
                } else {
                    channels::remove_invites(db, &env.channel_id, None)?;
                    if e.answer() == InviteAnswer::InviteAccepted {
                        channels::connect(db, &env.sender_user)?;
                        self.ensure_dm()?;
                        self.note(("accepted", &[], None), "")?;
                    }
                }
            }
            Some(Body::ContactJoined(e)) => {
                // every miss is forgotten: the next lookup asks for them all
                db.execute("DELETE FROM phone_lookup_misses", [])?;
                self.effects.push(Effect::ContactJoined { user: e.user_id });
            }
            // from a later version, or one that is only ever ephemeral: not
            // marked seen, as in [`Op::chat`]
            _ => return Ok(()),
        }
        self.mark_seen()
    }

    /// One line of history per event, or two told apart by [suffix].
    fn note(&self, event: (&str, &[String], Option<&str>), suffix: &str) -> Result<()> {
        let env = &self.env;
        let id = format!("ge-{}{suffix}", env.op_id);
        let (channel, actor) = (&env.channel_id, &env.sender_user);
        channels::note(self.db, &id, channel, actor, event, self.at())
    }
}

/// A live location's position or stop that does not open: the next one takes
/// its place, so it is neither waited for nor asked for again.
fn is_lossy(env: &Envelope) -> bool {
    const SILENT: u32 = 1;
    const LOCATION: u32 = 7;
    (env.flags >> 1) & 15 == LOCATION && env.flags & SILENT != 0 && env.ttl_sec > 0
}
