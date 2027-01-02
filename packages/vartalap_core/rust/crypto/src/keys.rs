//! This phone's own keys (AUTH_CONTRACT §17.1), made and stored as the Dart
//! `SignalStores` does: an identity for good, a signed key that is a new one every
//! month, and keys for a single use, each for one person who writes first.

use std::collections::VecDeque;

use prost::Message;

use crate::curve::{self, KeyPair};
use crate::proto::{IdentityKeyPair, PreKeyRecord, SignedPreKeyRecord};
use crate::session::{identity, stored};
use crate::{Bundle, Error, Records, Result};

/// How long a signed key is the current one. The one before it is kept: someone
/// may have got it just before.
const KEY_AGE: i64 = 30 * 24 * 3600 * 1000;

/// So many for a single use are made at a time, and the newest so many given out:
/// the server takes those it has not seen.
const BATCH: u32 = 100;

/// A key for a single use: its number, and its public half.
pub type OnceKey = (u32, Vec<u8>);

/// This phone's keys, to be published: made if there are none, the signed one
/// renewed if it is time, and with [more] further ones for a single use. Those are
/// beside the bundle, which has none.
pub fn own_keys(
    records: &mut impl Records,
    now: i64,
    more: bool,
) -> Result<(Bundle, Vec<OnceKey>)> {
    let none = records.read("self", "identity")?.is_none();
    if none {
        let pair = KeyPair::generate();
        let identity = IdentityKeyPair {
            public_key: Some(pair.public),
            private_key: Some(pair.private),
        };
        records.write("self", "identity", &identity.encode_to_vec())?;
        // as the Dart `generateRegistrationId`: 1 to 16380
        let registration = 1 + u32::from_be_bytes(curve::random()) % 16380;
        records.write("self", "registration", &registration.to_be_bytes())?;
        sign_key(records, 1, now)?;
        records.write("self", "next_prekey", &1u32.to_be_bytes())?;
    } else {
        renew(records, now)?;
    }
    if none || more {
        let next = number(records, "next_prekey")?.ok_or(missing("next_prekey"))?;
        for id in next..next + BATCH {
            let pair = KeyPair::generate();
            let key = PreKeyRecord {
                id: Some(id),
                public_key: Some(pair.public),
                private_key: Some(pair.private),
            };
            records.write("prekey", &id.to_string(), &key.encode_to_vec())?;
        }
        records.write("self", "next_prekey", &(next + BATCH).to_be_bytes())?;
    }
    published(records)
}

fn missing(what: &str) -> Error {
    Error::Storage(format!("no {what} of our own"))
}

fn number(records: &impl Records, what: &str) -> Result<Option<u32>> {
    let Some(bytes) = records.read("self", what)? else {
        return Ok(None);
    };
    let bytes = bytes.try_into().map_err(|_| Error::Storage(what.into()))?;
    Ok(Some(u32::from_be_bytes(bytes)))
}

fn sign_key(records: &mut impl Records, id: u32, now: i64) -> Result<()> {
    let (identity, _) = identity(records)?;
    let pair = KeyPair::generate();
    let signature = curve::sign(identity.private_key(), &pair.public)?;
    let key = SignedPreKeyRecord {
        id: Some(id),
        public_key: Some(pair.public),
        private_key: Some(pair.private),
        signature: Some(signature.to_vec()),
        timestamp: Some(now as u64),
    };
    records.write("signed_prekey", &id.to_string(), &key.encode_to_vec())?;
    records.write("self", "signed_prekey", &id.to_be_bytes())?;
    let at = (now / 1000) as u32;
    records.write("self", "signed_prekey_at", &at.to_be_bytes())
}

fn renew(records: &mut impl Records, now: i64) -> Result<()> {
    let made = number(records, "signed_prekey_at")?;
    if made.is_some_and(|at| now - i64::from(at) * 1000 < KEY_AGE) {
        return Ok(());
    }
    let current = number(records, "signed_prekey")?.unwrap_or(1);
    sign_key(records, current + 1, now)?;
    for old in 1..current {
        records.remove("signed_prekey", &old.to_string())?;
    }
    Ok(())
}

fn published(records: &impl Records) -> Result<(Bundle, Vec<OnceKey>)> {
    let (ours, registration_id) = identity(records)?;
    let id = number(records, "signed_prekey")?.unwrap_or(1);
    let signed = records.read("signed_prekey", &id.to_string())?;
    let signed: SignedPreKeyRecord = stored(&signed.ok_or(missing("signed key"))?)?;
    // some are used up: from the newest back, until there are enough
    let mut once = VecDeque::new();
    let next = number(records, "next_prekey")?.unwrap_or(1);
    for id in (1..next).rev() {
        if let Some(key) = records.read("prekey", &id.to_string())? {
            let key: PreKeyRecord = stored(&key)?;
            once.push_front((id, key.public_key().to_vec()));
            if once.len() == BATCH as usize {
                break;
            }
        }
    }
    let bundle = Bundle {
        registration_id,
        identity: ours.public_key().to_vec(),
        signed_pre_key_id: id,
        signed_pre_key: signed.public_key().to_vec(),
        signature: signed.signature().to_vec(),
        pre_key: None,
        quantum: None,
    };
    Ok((bundle, once.into()))
}
