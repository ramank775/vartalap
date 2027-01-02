//! Vartalap's end-to-end encryption, byte for byte what the Dart code writes
//! and reads: Signal sessions for 1:1, Sender Keys for groups, our sealed
//! payload (SYNC_PROTOCOL §6a.7) and the encrypted records they are kept in.
//! A phone can go from Dart to this and back with its chats and sessions.
//! Beside it, for phones that have the keys for it, Signal's own library
//! ([`signal`], §6a.9).
//!
//! Nothing here does I/O: what is stored goes through [`Records`]. A call that
//! fails may have written some of them already, so run each in one database
//! transaction and roll it back on an error.

mod curve;
mod devices;
mod group;
mod keys;
mod proto;
mod records;
mod sealed;
mod session;
mod signal;
#[cfg(test)]
mod tests;

pub use devices::{accept_devices, devices, sign_devices, Device};
pub use keys::{own_keys, OnceKey};
pub use records::RecordCipher;
pub use sealed::{
    applied, could_move, drop_group_key, group_key, open, reset_session, seal_devices, seal_dm,
    seal_group, session_device, start_session, takes_quantum, version, Context, Opened, Target,
    Version,
};
pub use session::Bundle;
pub use signal::{quantum_key, safety_number, QuantumKey};

/// Where the crypto records are kept: the Dart side's `e2ee_records` table,
/// plaintext here, encrypted by [`RecordCipher`] on the way to the disk.
pub trait Records {
    fn read(&self, namespace: &str, key: &str) -> Result<Option<Vec<u8>>>;
    fn write(&mut self, namespace: &str, key: &str, value: &[u8]) -> Result<()>;
    fn remove(&mut self, namespace: &str, key: &str) -> Result<()>;
}

pub type Result<T> = std::result::Result<T, Error>;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Error {
    /// Forged, damaged, for another op, or on a session we do not have: it
    /// will never open here.
    Invalid(&'static str),
    /// The same, in the words of Signal's library.
    Refused(String),
    /// Opened before: its key is gone.
    Duplicate,
    /// No session or group key for it.
    NoSession,
    /// The storage failed, not the message: worth another try.
    Storage(String),
}

impl std::fmt::Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Error::Invalid(why) => write!(f, "invalid: {why}"),
            Error::Refused(why) => write!(f, "refused: {why}"),
            Error::Duplicate => write!(f, "opened before"),
            Error::NoSession => write!(f, "no session"),
            Error::Storage(why) => write!(f, "storage: {why}"),
        }
    }
}

impl std::error::Error for Error {}
