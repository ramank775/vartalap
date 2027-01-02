//! The core: people's phones send each other encrypted messages over our chat
//! server. It encrypts and opens them, for several devices a person, keeps the
//! queue of what goes out, tries again, takes nothing twice, and does all of it
//! for a push that finds the app closed ([`wake`]).
//!
//! It does not know what is in a message. An [`App`] does: it gets each one's
//! bytes, in the transaction that opened it, and keeps them as it likes. The
//! two become one when the app is built, so nothing is paid for it on a phone.
//!
//! On the database the core has four tables of its own ([`TABLES`]); the app's
//! are beside them in the same file.

mod envelope;
mod outbox;
mod receive;
mod resend;
mod turn;
pub mod wake;

pub use envelope::{
    dm_channel, id_text, is_dm, made_ms, new_id, user_of, Envelope, AGAIN, SERVER_EVENT,
};
pub use outbox::{queue, Batch, Op};
pub use receive::{Cx, Opening};
pub use turn::{Answer, Given, Question, Turn};

use std::collections::{BTreeSet, HashSet};
use std::path::Path;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, UNIX_EPOCH};

pub use rusqlite;
use rusqlite::{params, Connection, OpenFlags, OptionalExtension, TransactionBehavior};
pub use vartalap_crypto as crypto;
use vartalap_crypto::{Bundle, OnceKey, RecordCipher, Records};

/// The envelope, from docs/proto.
#[allow(clippy::all)]
pub mod wire {
    include!(concat!(env!("OUT_DIR"), "/vartalap.v3.rs"));
}

/// What the core keeps, for an app that makes its database anew. (Vartalap's
/// is made by packages/vartalap_store/lib/src/schema.dart.)
pub const TABLES: &str = "
    CREATE TABLE e2ee_records (
      namespace TEXT NOT NULL, record_key TEXT NOT NULL, value BLOB NOT NULL,
      PRIMARY KEY (namespace, record_key));
    CREATE TABLE outbound_ops (
      op_id TEXT PRIMARY KEY, transport TEXT NOT NULL, kind TEXT NOT NULL,
      resource_id TEXT NOT NULL, payload BLOB NOT NULL, status TEXT NOT NULL,
      attempts INTEGER NOT NULL DEFAULT 0, next_retry_at INTEGER NOT NULL,
      dispatched_at INTEGER, last_error TEXT, created_at INTEGER NOT NULL,
      target_message_id TEXT, target_channel_id TEXT, sealed_payload BLOB,
      peer TEXT, retry_of TEXT);
    CREATE TABLE op_id_seen (
      channel_id TEXT NOT NULL, op_id TEXT NOT NULL, seen_at INTEGER NOT NULL,
      PRIMARY KEY (channel_id, op_id));
    CREATE TABLE sync_state (
      id INTEGER PRIMARY KEY CHECK (id = 1), newest_handled_ms INTEGER NOT NULL);";

/// How an outgoing op's envelope is marked.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Marks {
    /// Its class and whether it is silent (docs/SYNC_PROTOCOL.md §12.1).
    pub flags: u32,
    /// How long the server keeps it; 0: as long as it does.
    pub ttl_sec: u32,
    /// Worth nothing by the time someone could ask for it again.
    pub fleeting: bool,
}

/// What an app puts on the core. Everything the core calls while it receives
/// is in one transaction with the message itself: it is kept whole or, after an
/// error, not at all, and can be given again.
pub trait App {
    /// What an op leaves to be done once it is stored.
    type Effect;

    /// The `user_version` of the database this is written for.
    const SCHEMA: i64;

    /// Whether the op was dealt with before ([`Cx::mark_seen`]).
    fn is_seen(&self, cx: &Cx<Self::Effect>) -> Result<bool> {
        cx.is_seen_in(&cx.env.channel_id)
    }

    /// A message: what its sender's app put in. [retry_of]: the op it is sent
    /// again for, which did not open here; "" for none. Marked seen unless it
    /// should be given again one day, to a version that knows it.
    fn received(&mut self, cx: &mut Cx<Self::Effect>, payload: &[u8], retry_of: &str)
        -> Result<()>;

    /// One that does not open. True: ask its sender for it again.
    fn unopened(&mut self, cx: &mut Cx<Self::Effect>) -> Result<bool>;

    /// One the server keeps for no one, such as typing. [by_server]: an event
    /// of its own.
    fn ephemeral(
        &mut self,
        _cx: &mut Cx<Self::Effect>,
        _payload: &[u8],
        _by_server: bool,
    ) -> Result<()> {
        Ok(())
    }

    /// The server's own word, not encrypted: who joined what.
    fn server_event(&mut self, cx: &mut Cx<Self::Effect>, event: &[u8]) -> Result<()>;

    /// Whether the op's group is one of ours; what it says is dropped if not.
    /// [`Error::Ask`] to hear from the server first.
    fn knows_group(&mut self, cx: &mut Cx<Self::Effect>) -> Result<bool>;

    /// The sender's phone has new keys.
    fn noticed(&mut self, _cx: &mut Cx<Self::Effect>) -> Result<()> {
        Ok(())
    }

    /// The last word before an op is stored for good.
    fn finish(&mut self, _cx: &mut Cx<Self::Effect>) -> Result<()> {
        Ok(())
    }

    /// Who is in [group], ourselves too.
    fn members(&self, db: &Connection, group: &str) -> Result<Vec<String>>;

    /// The other person of a 1:1 [channel].
    fn peer(&self, db: &Connection, me: &str, channel: &str) -> Result<Option<String>>;

    /// How a queued op goes out, by its kind and what is in it.
    fn marks(&self, kind: &str, payload: &[u8]) -> Marks;

    /// The op for [message] is on its way.
    fn leaving(&self, _db: &Connection, _message: &str, _now: i64) -> Result<()> {
        Ok(())
    }

    /// The server has the op of [kind] for [message], since [at].
    fn sent(
        &self,
        _db: &Connection,
        _kind: &str,
        _message: &str,
        _at: i64,
        _now: i64,
    ) -> Result<()> {
        Ok(())
    }

    /// The op of [kind] for [message] will never get there: undo it.
    fn failed(
        &self,
        _db: &Connection,
        _op_id: &str,
        _kind: &str,
        _message: &str,
        _now: i64,
    ) -> Result<()> {
        Ok(())
    }

    /// [message] was to ourselves: sent, and read too.
    fn kept(&self, _db: &Connection, _message: &str, _now: i64) -> Result<()> {
        Ok(())
    }

    /// [user]'s keys turned out to be new as we wrote to them.
    fn new_identity(&self, _db: &Connection, _user: &str, _now: i64) -> Result<()> {
        Ok(())
    }

    /// Says in [payload] that this phone takes the new encryption, and reads it
    /// there. An app that started with it needs neither.
    fn flag_quantum(&self, _payload: &mut Vec<u8>) {}
    fn takes_quantum(&self, _payload: &[u8]) -> bool {
        false
    }
}

/// This phone's account, and the cipher of its key records.
struct Me {
    user: String,
    device: String,
    cipher: RecordCipher,
}

/// An account's database, with the app that is on it.
pub struct Store<A: App> {
    db: Connection,
    me: Arc<Me>,
    pub app: A,
    /// Ops the server wants us signed in again for: due, but for the app.
    for_app: HashSet<String>,
    sending: outbox::Sending,
    /// Whose keys the app is asking the server for.
    asking: BTreeSet<String>,
    /// Who takes the new encryption, and is still written to in the old one
    /// (§6a.9): their keys are worth a question.
    moving: BTreeSet<String>,
    /// Whose keys did not bear that out. Not asked again while this runs.
    staying: HashSet<String>,
    log: Vec<String>,
    /// The tables written to, as SQLite says.
    changed: Arc<Mutex<BTreeSet<String>>>,
}

pub type Result<T> = std::result::Result<T, Error>;

#[derive(Debug)]
pub enum Error {
    /// The file is of another version than [`App::SCHEMA`].
    Schema {
        found: i64,
        known: i64,
    },
    /// Nothing was stored: the app needs the server's answer to a GET of this
    /// path first. Give it that, and receive the op again.
    Ask(String),
    /// Only a running app can deal with this op. Nothing was stored, so it
    /// finds it as new.
    NeedsApp,
    Database(rusqlite::Error),
    Crypto(vartalap_crypto::Error),
}

impl std::fmt::Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Error::Schema { found, known } => write!(f, "schema {found}, not {known}"),
            Error::Ask(path) => write!(f, "needs the answer to {path}"),
            Error::NeedsApp => write!(f, "only the app can do this"),
            Error::Database(why) => write!(f, "database: {why}"),
            Error::Crypto(why) => write!(f, "crypto: {why}"),
        }
    }
}

impl std::error::Error for Error {}

impl From<rusqlite::Error> for Error {
    fn from(why: rusqlite::Error) -> Error {
        Error::Database(why)
    }
}

impl From<vartalap_crypto::Error> for Error {
    fn from(why: vartalap_crypto::Error) -> Error {
        Error::Crypto(why)
    }
}

impl<A: App> Store<A> {
    /// [user]'s account file, [key] its wrapping key from the phone's secure
    /// storage.
    pub fn open(path: &Path, user: &str, device: &str, key: [u8; 32], app: A) -> Result<Self> {
        // no CREATE: a missing file is the app's to make
        let mut db = Connection::open_with_flags(
            path,
            OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX,
        )?;
        // as `pragmas` in schema.dart
        db.execute_batch(
            "PRAGMA busy_timeout = 5000;
             PRAGMA journal_mode = WAL;
             PRAGMA synchronous = FULL;
             PRAGMA wal_autocheckpoint = 1000;
             PRAGMA foreign_keys = ON;",
        )?;
        let found = db.query_row("PRAGMA user_version", [], |row| row.get(0))?;
        if found != A::SCHEMA {
            return Err(Error::Schema {
                found,
                known: A::SCHEMA,
            });
        }
        let changed = Arc::new(Mutex::new(BTreeSet::new()));
        let tables = changed.clone();
        db.update_hook(Some(move |_, _: &str, table: &str, _| {
            let mut tables = tables.lock().unwrap_or_else(PoisonError::into_inner);
            if !tables.contains(table) {
                tables.insert(table.to_string());
            }
        }))?;
        Ok(Store {
            db,
            me: Arc::new(Me {
                user: user.into(),
                device: device.into(),
                cipher: RecordCipher::new(user, key),
            }),
            app,
            for_app: HashSet::new(),
            sending: Default::default(),
            asking: Default::default(),
            moving: Default::default(),
            staying: Default::default(),
            log: vec![],
            changed,
        })
    }

    /// The tables changed since the last time, for what is on screen.
    pub fn take_changed(&mut self) -> Vec<String> {
        let mut changed = self.changed.lock().unwrap_or_else(PoisonError::into_inner);
        std::mem::take(&mut *changed).into_iter().collect()
    }

    /// The app at its own tables. [work] gets this phone's user too.
    pub fn with<T>(
        &mut self,
        work: impl FnOnce(&mut A, &mut Connection, &str) -> Result<T>,
    ) -> Result<T> {
        work(&mut self.app, &mut self.db, &self.me.user)
    }

    /// What the encryption keeps, for what goes past the queue.
    pub fn with_keys<T>(&mut self, work: impl FnOnce(&mut Keys) -> Result<T>) -> Result<T> {
        let tx = self.db.transaction()?;
        let done = work(&mut Keys {
            db: &tx,
            cipher: &self.me.cipher,
        })?;
        tx.commit()?;
        Ok(done)
    }

    /// This phone's keys, to be published ([`crypto::own_keys`]), with the one for
    /// the new encryption: who sees it writes to us in that (§6a.9).
    pub fn own_keys(&mut self, now: i64, more: bool) -> Result<(Bundle, Vec<OnceKey>)> {
        let tx = self
            .db
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let mut records = Keys {
            db: &tx,
            cipher: &self.me.cipher,
        };
        let mut made = crypto::own_keys(&mut records, now, more)?;
        let time = UNIX_EPOCH + Duration::from_millis(now as u64);
        made.0.quantum = Some(crypto::quantum_key(&mut records, time)?);
        tx.commit()?;
        Ok(made)
    }

    /// What we and [user] can compare ([`crypto::safety_number`]).
    pub fn safety_number(&mut self, user: &str) -> Result<Option<String>> {
        let me = self.me.user.clone();
        self.with_keys(|keys| Ok(crypto::safety_number(keys, &me, user)?))
    }

    /// What we sent before [cutoff], as long as the server keeps it, and what has
    /// timed out cannot be asked for any more.
    pub fn forget_sent(&mut self, cutoff: i64, now: i64) -> Result<()> {
        let keys = Keys {
            db: &self.db,
            cipher: &self.me.cipher,
        };
        let stale = resend::stale(&keys, cutoff, now)?;
        if stale.is_empty() {
            return Ok(());
        }
        self.with_keys(|keys| {
            for op in &stale {
                keys.remove("sent", op)?;
            }
            Ok(())
        })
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
}

/// The `e2ee_records` table, in the transaction open on [db].
pub struct Keys<'a> {
    db: &'a Connection,
    cipher: &'a RecordCipher,
}
fn storage(why: rusqlite::Error) -> vartalap_crypto::Error {
    vartalap_crypto::Error::Storage(why.to_string())
}

impl Records for Keys<'_> {
    fn read(&self, namespace: &str, key: &str) -> vartalap_crypto::Result<Option<Vec<u8>>> {
        let mut query = self
            .db
            .prepare_cached("SELECT value FROM e2ee_records WHERE namespace = ? AND record_key = ?")
            .map_err(storage)?;
        let sealed: Option<Vec<u8>> = query
            .query_row([namespace, key], |row| row.get(0))
            .optional()
            .map_err(storage)?;
        sealed
            .map(|sealed| self.cipher.open(namespace, key, &sealed))
            .transpose()
    }

    fn write(&mut self, namespace: &str, key: &str, value: &[u8]) -> vartalap_crypto::Result<()> {
        self.db
            .prepare_cached(
                "INSERT OR REPLACE INTO e2ee_records (namespace, record_key, value)
                 VALUES (?, ?, ?)",
            )
            .and_then(|mut insert| {
                insert.execute(params![
                    namespace,
                    key,
                    self.cipher.seal(namespace, key, value)
                ])
            })
            .map_err(storage)?;
        Ok(())
    }

    fn remove(&mut self, namespace: &str, key: &str) -> vartalap_crypto::Result<()> {
        self.db
            .prepare_cached("DELETE FROM e2ee_records WHERE namespace = ? AND record_key = ?")
            .and_then(|mut delete| delete.execute([namespace, key]))
            .map_err(storage)?;
        Ok(())
    }
}
