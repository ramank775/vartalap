//! Group messages: Sender Keys in the format of libsignal_protocol_dart (a
//! numbered key; Signal's own library now names it by a UUID and cannot read
//! these).

use hmac::Mac;
use prost::Message;

use crate::curve::{self, KeyPair};
use crate::proto::{
    SenderChainKey, SenderKeyDistributionMessage, SenderKeyMessage, SenderKeyRecord,
    SenderKeyState, SenderSigningKey,
};
use crate::session::{
    decrypt_cbc, derive, encrypt_cbc, field, hmac, stored, versioned, wire, MAX_SKIP, VERSION,
};
use crate::{Error, Records, Result};

const SIGNATURE: usize = 64;
const MAX_STATES: usize = 5;

/// A sender's key in a group, as `SenderKeyName` spells it.
pub fn name(group: &str, user: &str, device: &str) -> String {
    format!("{group}::{user}.{device}::1")
}

impl SenderChainKey {
    fn step(&self, by: u8, iteration: u32) -> SenderChainKey {
        let seed = hmac(self.seed(), &[&[by]]).finalize().into_bytes();
        SenderChainKey {
            iteration: Some(iteration),
            seed: Some(seed.to_vec()),
        }
    }

    fn next(&self) -> Result<SenderChainKey> {
        Ok(self.step(
            2,
            self.iteration()
                .checked_add(1)
                .ok_or(Error::Invalid("counter"))?,
        ))
    }

    fn message_key(&self) -> SenderChainKey {
        self.step(1, self.iteration())
    }

    /// Of a message key: the iv, then the key.
    fn cipher(&self) -> [u8; 48] {
        derive(&[0; 32], self.seed(), "WhisperGroup")
    }
}

fn load(records: &impl Records, name: &str) -> Result<SenderKeyRecord> {
    Ok(records
        .read("sender_key", name)?
        .map(|bytes| stored(&bytes))
        .transpose()?
        .unwrap_or_default())
}

fn save(records: &mut impl Records, name: &str, record: &SenderKeyRecord) -> Result<()> {
    records.write("sender_key", name, &record.encode_to_vec())
}

/// Our key for the group, made if there is none, as handed to a member.
pub fn distribution(records: &mut impl Records, name: &str) -> Result<Vec<u8>> {
    let mut record = load(records, name)?;
    if record.states.is_empty() {
        let signing = KeyPair::generate();
        record.states.push(SenderKeyState {
            id: Some(u32::from_be_bytes(curve::random()) >> 1),
            chain_key: Some(SenderChainKey {
                iteration: Some(0),
                seed: Some(curve::random::<32>().to_vec()),
            }),
            signing_key: Some(SenderSigningKey {
                public: Some(signing.public),
                private: Some(signing.private),
            }),
            message_keys: vec![],
        });
        save(records, name, &record)?;
    }
    let state = &record.states[0];
    let chain = state.chain_key.clone().unwrap_or_default();
    let mut out = vec![VERSION];
    SenderKeyDistributionMessage {
        id: Some(state.id()),
        iteration: Some(chain.iteration()),
        chain_key: chain.seed,
        signing_key: state.signing_key.as_ref().and_then(|k| k.public.clone()),
    }
    .encode(&mut out)
    .expect("a Vec grows");
    Ok(out)
}

/// A member handed us their key.
pub fn accept(records: &mut impl Records, name: &str, distribution: &[u8]) -> Result<()> {
    let message: SenderKeyDistributionMessage = wire(versioned(distribution)?)?;
    let signing = field(message.signing_key)?;
    curve::point(&signing)?;
    let mut record = load(records, name)?;
    record.states.insert(
        0,
        SenderKeyState {
            id: Some(field(message.id)?),
            chain_key: Some(SenderChainKey {
                iteration: Some(field(message.iteration)?),
                seed: Some(field(message.chain_key)?),
            }),
            signing_key: Some(SenderSigningKey {
                public: Some(signing),
                private: None,
            }),
            message_keys: vec![],
        },
    );
    record.states.truncate(MAX_STATES);
    save(records, name, &record)
}

pub fn encrypt(records: &mut impl Records, name: &str, plain: &[u8]) -> Result<Vec<u8>> {
    let mut record = load(records, name)?;
    let state = record.states.first_mut().ok_or(Error::NoSession)?;
    let chain = state.chain_key.clone().unwrap_or_default();
    let cipher = chain.message_key().cipher();
    let mut out = vec![VERSION];
    SenderKeyMessage {
        id: Some(state.id()),
        iteration: Some(chain.iteration()),
        ciphertext: Some(encrypt_cbc(&cipher[16..], &cipher[..16], plain)?),
    }
    .encode(&mut out)
    .expect("a Vec grows");
    let signing = state
        .signing_key
        .as_ref()
        .and_then(|k| k.private.as_deref());
    out.extend(curve::sign(signing.ok_or(Error::NoSession)?, &out)?);
    state.chain_key = Some(chain.next()?);
    save(records, name, &record)?;
    Ok(out)
}

pub fn decrypt(records: &mut impl Records, name: &str, message: &[u8]) -> Result<Vec<u8>> {
    let mut record = load(records, name)?;
    let end = message
        .len()
        .checked_sub(SIGNATURE)
        .ok_or(Error::Invalid("too short"))?;
    let (signed, signature) = message.split_at(end);
    let parsed: SenderKeyMessage = wire(versioned(signed)?)?;
    let (id, iteration) = (field(parsed.id)?, field(parsed.iteration)?);
    let ciphertext = field(parsed.ciphertext)?;
    let state = record
        .states
        .iter_mut()
        .find(|s| s.id() == id)
        .ok_or(Error::Invalid("no group key"))?;
    let signing = state
        .signing_key
        .as_ref()
        .map(|k| k.public())
        .unwrap_or_default();
    if !curve::verify(signing, signed, signature) {
        return Err(Error::Invalid("signature"));
    }
    let cipher = message_key(state, iteration)?.cipher();
    let plain = decrypt_cbc(&cipher[16..], &cipher[..16], &ciphertext)?;
    save(records, name, &record)?;
    Ok(plain)
}

fn message_key(state: &mut SenderKeyState, iteration: u32) -> Result<SenderChainKey> {
    let mut chain = state.chain_key.clone().unwrap_or_default();
    if chain.iteration() > iteration {
        let kept = state
            .message_keys
            .iter()
            .position(|k| k.iteration() == iteration);
        return kept
            .map(|at| state.message_keys.remove(at))
            .ok_or(Error::Duplicate);
    }
    if iteration - chain.iteration() > MAX_SKIP {
        return Err(Error::Invalid("too far ahead"));
    }
    while chain.iteration() < iteration {
        state.message_keys.push(chain.message_key());
        if state.message_keys.len() > MAX_SKIP as usize {
            state.message_keys.remove(0);
        }
        chain = chain.next()?;
    }
    state.chain_key = Some(chain.next()?);
    Ok(chain.message_key())
}
