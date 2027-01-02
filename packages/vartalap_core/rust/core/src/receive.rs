//! One op from the server, start to finish.

use rusqlite::{params, Connection, TransactionBehavior};

use crate::envelope::{dm_channel, is_dm, Envelope, SERVER_EVENT};
use crate::{resend, App, Result, Store};

/// The op being received, in its transaction.
pub struct Cx<'a, E> {
    pub db: &'a Connection,
    /// This phone's user.
    pub me: &'a str,
    pub env: Envelope,
    pub now: i64,
    /// What is left to do once it is stored.
    pub effects: Vec<E>,
    /// For the tester log.
    pub log: Vec<String>,
    /// [`Opened::can_move`].
    can_move: bool,
}

impl<E> Cx<'_, E> {
    /// An op is applied once (§7.2): it is remembered in [channel].
    pub fn mark_seen(&self, channel: &str) -> Result<()> {
        self.db
            .prepare_cached(
                "INSERT OR IGNORE INTO op_id_seen (channel_id, op_id, seen_at) VALUES (?, ?, ?)",
            )?
            .execute(params![channel, self.env.op_id, self.now])?;
        Ok(())
    }

    pub fn is_seen_in(&self, channel: &str) -> Result<bool> {
        Ok(self
            .db
            .prepare_cached("SELECT 1 FROM op_id_seen WHERE channel_id = ? AND op_id = ?")?
            .exists([channel, &self.env.op_id])?)
    }
}

/// What was in an op's sealed payload.
#[derive(Clone, Debug, PartialEq)]
pub enum Opening {
    /// What the sender's app put in, and the op it re-sends ("" for none).
    Read { payload: Vec<u8>, retry_of: String },
    /// Something for the encryption itself, dealt with.
    Taken,
    /// It will never open here, and why.
    Never(String),
}

/// An [`Opening`], and what it showed of the sender's phone.
pub struct Opened {
    pub what: Opening,
    pub new_identity: bool,
    /// It takes the new encryption, as we do, and we write to it in the old one.
    pub can_move: bool,
}

impl From<Opening> for Opened {
    fn from(what: Opening) -> Opened {
        Opened {
            what,
            new_identity: false,
            can_move: false,
        }
    }
}

impl<A: App> Store<A> {
    /// Receives one op: opens it, has the app store it, and queues what must be
    /// sent back for it to be read. What is left to do comes back; an op that
    /// fails has changed nothing and can be given again.
    pub fn receive(&mut self, env: &Envelope, now: i64) -> Result<Vec<A::Effect>> {
        let me = self.me.clone();
        self.receive_with(env, now, |app, db, env| {
            resend::open(app, db, &me, env, now)
        })
    }

    /// [`Store::receive`] with another way to open what is sealed.
    pub fn receive_with<O: Into<Opened>>(
        &mut self,
        env: &Envelope,
        now: i64,
        open: impl FnOnce(&A, &Connection, &Envelope) -> Result<O>,
    ) -> Result<Vec<A::Effect>> {
        // Immediate: another engine of the app may be receiving the same op
        let tx = self
            .db
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let mut cx = Cx {
            db: &tx,
            me: &self.me.user,
            env: env.clone(),
            now,
            effects: vec![],
            log: vec![],
            can_move: false,
        };
        apply(&mut self.app, &mut cx, open)?;
        if self.app.is_seen(&cx)? {
            resend::applied(&tx, &self.me, env)?;
        }
        self.app.finish(&mut cx)?;
        let Cx {
            effects,
            log,
            can_move,
            ..
        } = cx;
        tx.commit()?;
        self.log.extend(log);
        if can_move && !self.staying.contains(&env.sender_user) {
            self.moving.insert(env.sender_user.clone());
        }
        Ok(effects)
    }
}

fn apply<A: App, O: Into<Opened>>(
    app: &mut A,
    cx: &mut Cx<A::Effect>,
    open: impl FnOnce(&A, &Connection, &Envelope) -> Result<O>,
) -> Result<()> {
    let env = cx.env.clone();
    if env.channel_id.is_empty() || env.op_id.is_empty() || env.payload.is_empty() {
        return Ok(());
    }
    let op = format!("channel={} op_id={}", env.channel_id, env.op_id);
    let by_server = env.payload[0] == SERVER_EVENT;
    if env.ephemeral {
        if by_server {
            return app.ephemeral(cx, &env.payload[1..], true);
        }
        // one that does not open is dropped
        return match open(app, cx.db, &env)?.into().what {
            Opening::Read { payload, .. } => app.ephemeral(cx, &payload, false),
            _ => Ok(()),
        };
    }
    if app.is_seen(cx)? {
        return Ok(());
    }
    if by_server {
        return app.server_event(cx, &env.payload[1..]);
    }
    // A DM is never created nor announced: its first op introduces it. Its id
    // must be ours and the sender's, as the server checks too.
    if is_dm(&env.channel_id) {
        let sender = &env.sender_user;
        if sender.is_empty() || dm_channel(cx.me, sender) != env.channel_id {
            cx.log.push(format!(
                "InboundReceiver: dropping {op}, whose chat is not ours with its sender"
            ));
            return Ok(());
        }
    } else if !app.knows_group(cx)? {
        // not ours to see, so there is nowhere to store it
        cx.log.push(format!(
            "InboundReceiver: dropping {op}, of an unknown group"
        ));
        return Ok(());
    }
    // Opened before a chat is made: a group key never makes one.
    let opened = open(app, cx.db, &env)?.into();
    if opened.new_identity {
        app.noticed(cx)?;
    }
    cx.can_move = opened.can_move;
    match opened.what {
        Opening::Read { payload, retry_of } => app.received(cx, &payload, &retry_of),
        Opening::Taken => Ok(()),
        Opening::Never(why) => {
            if app.unopened(cx)? {
                let line =
                    format!("InboundReceiver: cannot decrypt {op} ({why}); asking for a re-send");
                cx.log.push(line);
                resend::ask_again(cx.db, cx.me, &env, cx.now)?;
            }
            Ok(())
        }
    }
}
