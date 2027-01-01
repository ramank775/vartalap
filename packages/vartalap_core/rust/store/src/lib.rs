//! The account's database, and what an op from the server does to it: the Dart
//! `ChatStore` and `InboundReceiver`, over the same file.
//!
//! Dart keeps the schema and its migrations until everything has moved here
//! (RUST_CORE_PLAN phase 3), so a file it has not made or upgraded is refused.
//! Every op is one transaction: it is stored whole or not at all, and the
//! encryption's own steps with it.

mod channels;
mod envelope;
mod live;
#[macro_use]
mod messages;
mod notify;
mod receive;
mod sealed;
mod sending;

pub use channels::{Group, Roster};
pub use envelope::Envelope;
pub use notify::{Chat, Line, Unread};
pub use receive::{Effect, Opening};
pub use sending::Batch;

use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::sync::Arc;

use rusqlite::{params, Connection, OpenFlags, OptionalExtension};
use vartalap_crypto::{RecordCipher, Records};

/// The payloads, from docs/proto.
#[allow(clippy::all)]
pub mod proto {
    pub mod payload {
        include!(concat!(env!("OUT_DIR"), "/vartalap.v3.payload.rs"));
    }
    pub mod wire {
        include!(concat!(env!("OUT_DIR"), "/vartalap.v3.rs"));
    }
}

/// `schemaVersion` in packages/vartalap_store/lib/src/schema.dart.
pub const SCHEMA: i64 = 15;

pub struct Store {
    db: Connection,
    me: Arc<Me>,
    /// Settings › Privacy › Read receipts (decision 223): while off, a DM
    /// peer's read receipt counts as delivered only.
    pub read_receipts: bool,
    /// No app is running to do what an [`Effect`] asks, as for a push that
    /// finds it closed: see [`Error::NeedsApp`].
    pub alone: bool,
    /// §28: what we asked whom for, by channel and peer: the times between
    /// which a returned copy of our own message is kept.
    pub asked: HashMap<(String, String), (i64, i64)>,
    /// Ops the server turned down: due, but for the app ([`Store::answered`]).
    refused: HashSet<String>,
}

/// This phone's account, and the cipher of its key records.
struct Me {
    user: String,
    device: String,
    cipher: RecordCipher,
}

pub type Result<T> = std::result::Result<T, Error>;

#[derive(Debug)]
pub enum Error {
    /// The file is of another version than [`SCHEMA`]: the Dart side opens it
    /// first.
    Schema(i64),
    /// We hold no such group. Nothing was stored: ask the server for it and
    /// receive the op again with its answer.
    UnknownGroup(String),
    /// With [`Store::alone`]: only the app can deal with this op. Nothing was
    /// stored, so it finds it as new.
    NeedsApp,
    Database(rusqlite::Error),
    Crypto(vartalap_crypto::Error),
}

impl std::fmt::Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Error::Schema(found) => write!(f, "schema {found}, not {SCHEMA}"),
            Error::UnknownGroup(id) => write!(f, "unknown group {id}"),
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

impl Store {
    /// [user]'s account file, [key] its wrapping key from the phone's secure
    /// storage.
    pub fn open(path: &Path, user: &str, device: &str, key: [u8; 32]) -> Result<Store> {
        // no CREATE: a missing file is the Dart side's to make
        let db = Connection::open_with_flags(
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
        let version = db.query_row("PRAGMA user_version", [], |row| row.get(0))?;
        if version != SCHEMA {
            return Err(Error::Schema(version));
        }
        Ok(Store {
            db,
            me: Arc::new(Me {
                user: user.into(),
                device: device.into(),
                cipher: RecordCipher::new(user, key),
            }),
            read_receipts: true,
            alone: false,
            asked: HashMap::new(),
            refused: HashSet::new(),
        })
    }
}

/// The `e2ee_records` table (the Dart `E2eeRecordStore`), in the transaction
/// open on [db].
struct Table<'a> {
    db: &'a Connection,
    cipher: &'a RecordCipher,
}

fn storage(why: rusqlite::Error) -> vartalap_crypto::Error {
    vartalap_crypto::Error::Storage(why.to_string())
}

impl Records for Table<'_> {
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
